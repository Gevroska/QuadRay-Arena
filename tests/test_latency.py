# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic CPU-only checks. No Vulkan loader, driver, GPU or game data."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "latency.hpp"
#include <cassert>
#include <cstddef>
using namespace qr::latency;

static void clocks() {
#ifdef _WIN32
    const auto a = qpc_us();
    assert(a && a <= qpc_us());
#endif
    Trace t{1, 4, {11, 12, 14, 17, 18, 19, 21}};
    auto result = correlate(t);
    assert(result && !result->queue_age_us && !result->arrival_to_return_us);
    t.input_id = 9;
    assert(!correlate(t));
    t.input_arrival_us = 8;
    t.input_consumed_us = 13;
    result = correlate(t);
    assert(result && result->frame_id == 1 && result->map_generation == 4 && result->input_id == 9);
    assert(result->queue_age_us == 5 && result->arrival_to_return_us == 13);
    assert(result->simulation_us == 3 && result->handoff_us == 3 && result->submission_us == 1);
    assert(result->present_call_us == 2 && result->sample_to_return_us == 9);
    t.input_arrival_us = 14;
    assert(!correlate(t));
    t.input_arrival_us = 8;
    t.input_consumed_us = 15;
    assert(!correlate(t));
    t.input_consumed_us = 13;
    for (unsigned i = 0; i < t.stamps_us.size(); ++i) {
        auto wrong = t;
        wrong.stamps_us[i] = 0;
        assert(!correlate(wrong));
    }
    t.frame_id = UINT64_MAX;
    assert(!correlate(t));
    t.frame_id = 1;
    t.map_generation = 0;
    assert(!correlate(t));
}

static void temporal(unsigned ratio) {
    History h;
    View v{1, 1, 1, 1280, 720, 1280 * ratio, 720 * ratio};
    v.world_to_clip = {1,0,0,0, 0,1,0,0, 0,0,1,1, 0,0,-1,0};
    std::vector<Triangle> mesh{{1}, {2}, {0}};
    mesh[0].vertices[0][0] = 0.1f;
    mesh[1].vertices[0][0] = 0.25f;
    auto first = h.prepare(v, mesh);
    assert(first && first->reset && first->previous_world_to_clip == v.world_to_clip);
    assert(!h.previous_poses()[0].vertices[0][3]);
    assert(h.commit(1));
    std::swap(mesh[0], mesh[1]);
    mesh[0].vertices[0][0] = 0.5f;
    v.frame_id = 2;
    v.world_to_clip[12] = -0.125f;
    auto p = h.prepare(v, mesh);
    assert(p && !p->reset && p->previous_world_to_clip == first->world_to_clip);
    auto &poses = h.previous_poses();
    assert(poses.size() == 3 && !poses[2].vertices[0][3]);
    assert(poses[0].vertices[0][0] == 0.25f && poses[0].vertices[0][3] == 1);
    assert(poses[1].vertices[0][0] == 0.1f);
    auto params = motion_params(*p, 17, 3);
    static_assert(offsetof(MotionParams, world_count) == 128);
    static_assert(offsetof(MotionParams, jitter_x_px) == 136);
    static_assert(offsetof(MotionParams, reset) == 144);
    static_assert(offsetof(MotionParams, frame_id) == 152);
    assert(params.frame_id == 2 && !params.reserved);
    assert(!params.reset && params.moving_count == 3 && params.world_count == 17);
    // At clip w=1, -0.125 camera shift and +0.25 object shift combine to -80 px.
    float now = mesh[0].vertices[0][0] + params.current[12];
    float old = poses[0].vertices[0][0] + params.previous[12];
    assert((old - now) * v.input_width / 2 == -80);
    assert((params.previous[12] - params.current[12]) * v.input_width / 2 == 80);
    assert(h.commit(2));
    mesh.push_back(mesh[0]);
    ++v.frame_id;
    assert(h.prepare(v, mesh));
    assert(!poses[0].vertices[0][3] && !poses[3].vertices[0][3]);
    assert(h.commit(3));
    mesh.pop_back();
    const unsigned period = 8 * ratio * ratio;
    for (unsigned i = 4; i <= period + 1; ++i) {
        v.frame_id = i;
        p = h.prepare(v, mesh);
        assert(p && !p->reset && std::abs(p->jitter_x_px) <= .5f && std::abs(p->jitter_y_px) <= .5f);
        if (i == 4) assert(!poses[0].vertices[0][3]);
        assert(h.commit(i));
    }
    assert(p->jitter_x_px == first->jitter_x_px && p->jitter_y_px == first->jitter_y_px);
    auto expect_reset = [&](bool cut = false) {
        ++v.frame_id;
        auto next = h.prepare(v, mesh, cut);
        assert(next && next->reset && next->jitter_y_px == first->jitter_y_px);
        assert(!poses[0].vertices[0][3] && h.commit(v.frame_id));
    };
    expect_reset(true);
    ++v.frame_id;
    expect_reset();
    ++v.history_epoch;
    expect_reset();
    ++v.map_generation;
    v.history_epoch = 1;
    expect_reset();
    v.input_width /= 2;
    expect_reset();
    v.output_height /= 2;
    expect_reset();
    h.invalidate();
    expect_reset();
    assert(!h.prepare(v, mesh));
    expect_reset();
    ++v.frame_id;
    assert(h.prepare(v, mesh) && !h.commit(v.frame_id - 1));
    expect_reset();
    ++v.frame_id;
    assert(h.prepare(v, mesh) && !h.prepare(v, mesh));
    expect_reset();
    ++v.frame_id;
    auto bad = v;
    --bad.map_generation;
    assert(!h.prepare(bad, mesh));
    bad = v;
    bad.exposure = NAN;
    assert(!h.prepare(bad, mesh));
    bad = v;
    bad.world_to_clip[4] = INFINITY;
    assert(!h.prepare(bad, mesh));
    bad = v;
    bad.frame_id = UINT64_MAX;
    assert(!h.prepare(bad, mesh));
    bad = v;
    bad.input_width = 0;
    assert(!h.prepare(bad, mesh));
}

#ifdef QR_LATENCY_VULKAN
static std::vector<int> events;
static bool reject;
static VkResult wait_result = VK_SUCCESS, sleep_result = VK_SUCCESS;
static uint64_t signal_value;
static VKAPI_ATTR VkResult VKAPI_CALL configure(VkDevice, VkSwapchainKHR,
                                                const VkLatencySleepModeInfoNV *m) {
    assert(m && m->sType == VK_STRUCTURE_TYPE_LATENCY_SLEEP_MODE_INFO_NV && !m->pNext);
    assert(!m->minimumIntervalUs && (!m->lowLatencyBoost || m->lowLatencyMode));
    events.push_back(10 + m->lowLatencyMode + m->lowLatencyBoost);
    return reject && m->lowLatencyMode ? VK_ERROR_INITIALIZATION_FAILED : VK_SUCCESS;
}
static VKAPI_ATTR VkResult VKAPI_CALL pace(VkDevice, VkSwapchainKHR, const VkLatencySleepInfoNV *s) {
    assert(s->signalSemaphore && s->value == ++signal_value);
    events.push_back(20);
    return sleep_result;
}
static VKAPI_ATTR VkResult VKAPI_CALL poll(VkDevice, const VkSemaphoreWaitInfo *w, uint64_t ns) {
    assert(w->semaphoreCount == 1 && *w->pValues == signal_value && ns <= 1000000);
    events.push_back(21);
    return wait_result;
}
static VKAPI_ATTR void VKAPI_CALL mark(VkDevice, VkSwapchainKHR, const VkSetLatencyMarkerInfoNV *m) {
    assert(m->presentID == 100 || m->presentID == 101);
    events.push_back(m->marker);
}
static VKAPI_ATTR void VKAPI_CALL timings(VkDevice, VkSwapchainKHR, VkGetLatencyMarkerInfoNV *info) {
    assert(info->timingCount && info->pTimings);
    info->timingCount = 1;
    auto &r = *info->pTimings;
    assert(r.sType == VK_STRUCTURE_TYPE_LATENCY_TIMINGS_FRAME_REPORT_NV);
    r.presentID = 100;
    r.gpuRenderStartTimeUs = 100000;
    r.gpuRenderEndTimeUs = 100300;
    r.driverStartTimeUs = 5;
    r.driverEndTimeUs = 4;
}

static unsigned queries;
static VKAPI_ATTR void VKAPI_CALL delayed(VkDevice, VkSwapchainKHR, VkGetLatencyMarkerInfoNV *info) {
    assert(info->timingCount >= 4);
    auto *r = info->pTimings;
    info->timingCount = 0;
    if (++queries == 1) return;
    info->timingCount = 4;
    r[0].presentID = 101;
    r[0].driverStartTimeUs = r[0].driverEndTimeUs = 50;
    r[1].presentID = 99; // Unrelated, even if its timestamps are valid.
    r[1].gpuRenderStartTimeUs = 1;
    r[1].gpuRenderEndTimeUs = 900;
    r[2].presentID = 100;
    r[2].gpuRenderStartTimeUs = 5;
    r[2].gpuRenderEndTimeUs = queries == 2 ? 11 : 100;
    r[2].osRenderQueueStartTimeUs = 10;
    r[2].osRenderQueueEndTimeUs = queries == 2 ? 9 : 13;
    r[3] = r[2];
}

static VKAPI_ATTR void VKAPI_CALL ignore_marker(VkDevice, VkSwapchainKHR,
                                                const VkSetLatencyMarkerInfoNV *) {}

static void diagnostics(Device d) {
    d.timings = delayed;
    d.marker = ignore_marker;
    signal_value = 0;
    Reflex r;
    Diagnostics run;
    Trace t{100, 4, {11, 12, 14, 17, 18, 19, 21}, 9, 8, 13};
    assert(!run.reset(r, 4) && !run.record(t) && !run.poll());
    assert(r.open(d, Mode::off) && !run.reset(r, 0) && run.reset(r, 4));
    auto present = [&](uint64_t id) {
        assert(r.begin(id, 1));
        assert(!run.record(t));
        for (unsigned i = 0; i < unsigned(Stage::count); ++i) assert(r.mark(id, Stage(i)));
    };
    present(100);
    auto wrong = t;
    wrong.map_generation = 5;
    assert(!run.record(wrong));
    wrong = t;
    wrong.frame_id = 99;
    assert(!run.record(wrong));
    assert(run.record(t) && !run.record(t) && run.poll());
    auto s = run.summary();
    assert(s.mode == Mode::off && s.map_generation == 4 && !s.dropped);
    assert(s.simulation.count == 1 && s.handoff.median_us == 3 && s.submission.p99_us == 1);
    assert(s.present_call.median_us == 2 && s.sample_to_return.p95_us == 9);
    assert(!s.gpu_render.count && !s.gpu_render.median_us && !s.gpu_render.p99_us);
    t = {101, 4, {30, 30, 30, 30, 30, 30, 30}};
    present(101);
    assert(run.record(t) && run.poll() && queries == 2);
    s = run.summary();
    assert(s.simulation.count == 2 && s.simulation.median_us == 0);
    assert(s.queue_age.count == 1 && s.queue_age.p95_us == 5 && s.arrival_to_return.p99_us == 13);
    assert(s.driver.count == 1 && s.driver.median_us == 0 && !s.os_queue.count);
    assert(s.gpu_render.count == 1 && s.gpu_render.p99_us == 6);
    assert(run.poll() && run.poll());
    s = run.summary();
    assert(s.os_queue.count == 1 && s.os_queue.median_us == 3);
    assert(s.gpu_render.count == 1 && s.gpu_render.p99_us == 6);
    t.frame_id = 102;
    t.stamps_us[2] = 0;
    present(102);
    assert(!run.record(t) && !run.record(t) && run.summary().dropped == 1);
    assert(r.set_mode(Mode::on) && r.set_mode(Mode::off) && !run.poll());
    assert(r.set_mode(Mode::boost) && run.reset(r, 5));
    s = run.summary();
    assert(s.mode == Mode::boost && !s.dropped && !s.simulation.count && !s.gpu_render.count);
    for (size_t i = 0; i <= Diagnostics::capacity; ++i) {
        const uint64_t start = 1000 + 200 * i;
        const uint64_t end = start + 100 - i % 100;
        t = {103 + i, 5, {start, start, end, end, end, end, end}};
        present(t.frame_id);
        assert(run.record(t) == (i < Diagnostics::capacity));
        if (i == 99) {
            s = run.summary();
            assert(s.simulation.count == 100 && s.simulation.median_us == 50);
            assert(s.simulation.p95_us == 95 && s.simulation.p99_us == 99);
        }
    }
    assert(run.poll());
    s = run.summary();
    assert(s.dropped == 1 && s.simulation.count == Diagnostics::capacity && !s.gpu_render.count);
    assert(run.reset(r, 5) && !run.record(t) && !run.summary().simulation.count);
    assert(r.close() && r.open(d, Mode::boost) && !run.poll());
    assert(run.reset(r, 5));
    r.observe_device_result(d.device, VK_ERROR_DEVICE_LOST);
    assert(!run.poll() && r.close_after_device_loss(d.device, Reflex::HostAccess::quiescent));
}

static void timed_recovery() {
    constexpr uint64_t start = 1000000;
    RecoveryBudget budget;
    assert(budget.charge(start) == 1 && budget.ready_after_warmup(start));
    assert(budget.charge(start) == 2);
    assert(!budget.ready_after_warmup(start + 200000));
    assert(!budget.ready_after_warmup(start + 200001));
    assert(budget.ready_after_warmup(start + 200002));
    assert(budget.ready_after_warmup()); // Early success clears the remaining delay.

    constexpr uint64_t next = start + 300000;
    assert(budget.charge(next) == 3);
    assert(!budget.ready_after_warmup(next));
    assert(!budget.ready_after_warmup(next + 100000));
    assert(!budget.ready_after_warmup(next + 199999));
    assert(budget.ready_after_warmup(next + 200000));
    // Warmups did not repay debt. Later charges retain the full backoff.
    for (unsigned i = 4; i <= RecoveryBudget::limit; ++i) {
        const uint64_t drain = next + i * 1000000;
        assert(budget.charge(drain) == i);
        const unsigned delay = i == 4 ? 16 : i == 5 ? 32 : 64;
        for (unsigned n = 0; n < delay; ++n)
            assert(!budget.ready_after_warmup(drain + 200000 + n));
        assert(budget.ready_after_warmup(drain + 200000 + delay));
    }
    assert(!budget.available());

    // A missing stamp or either kind of clock regression invalidates this
    // charge even when later warmups would satisfy the elapsed time.
    for (uint64_t bad : {uint64_t{0}, start - 1, start + 210000}) {
        budget = {};
        assert(budget.charge() == 1 && budget.charge(start) == 2);
        assert(!budget.ready_after_warmup(start + 220000));
        assert(!budget.ready_after_warmup(start + 230000));
        assert(!budget.ready_after_warmup(bad));
        assert(!budget.ready_after_warmup(start + 240000));
        assert(budget.ready_after_warmup(start + 250000));
    }

    // A new charge starts its own warmup sequence and clock.
    budget = {};
    assert(budget.charge() == 1 && budget.charge(start) == 2);
    assert(!budget.ready_after_warmup(start + 100000));
    assert(!budget.ready_after_warmup(start + 150000));
    assert(budget.charge(next) == 3);
    assert(!budget.ready_after_warmup(next + 200000));
    assert(!budget.ready_after_warmup(next + 200001));
    assert(budget.ready_after_warmup(next + 200002));

    // Fast warmups still qualify by count. An ordinary charge forgets the drain.
    budget = {};
    assert(budget.charge() == 1 && budget.charge(start) == 2);
    for (unsigned n = 0; n < 4; ++n) assert(!budget.ready_after_warmup(start + n));
    assert(budget.ready_after_warmup(start + 4));
    assert(budget.charge() == 3);
    for (unsigned n = 0; n < 8; ++n) assert(!budget.ready_after_warmup(next + n));
    assert(budget.ready_after_warmup(next + 8));

    // The first warmup coincides with the drain. Zero is an offset here.
    constexpr uint64_t offsets[] = {0, 20000, 100000, 199000, 300000, 400000, 500000, 600000, 700000};
    for (bool timed : {false, true}) {
        budget = {};
        assert(budget.charge() == 1 && budget.charge() == 2);
        assert(budget.charge(timed ? start : 0) == 3);
        unsigned i = 0;
        for (uint64_t offset : offsets) {
            assert(budget.ready_after_warmup(start + offset) == (i >= (timed ? 4u : 8u)));
            ++i;
        }
    }
}

static void discard_simulation(Device d) {
    RecoveryBudget budget;
    for (unsigned i = 0; i < 2 * RecoveryBudget::interval; ++i) budget.presented();
    for (unsigned i = 1; i <= 8; ++i) {
        assert(budget.available() && budget.charge() == i);
        const unsigned expected[] = {0, 0, 4, 8, 16, 32, 64, 64, 64};
        for (unsigned n = 0; n < expected[i]; ++n) assert(!budget.ready_after_warmup());
        assert(budget.ready_after_warmup() && budget.ready_after_warmup());
    }
    assert(!budget.available());
    for (unsigned i = 0; i < 20; ++i) {
        for (unsigned n = 1; n < RecoveryBudget::interval; ++n) budget.presented();
        assert(!budget.available());
        budget.presented();
        assert(budget.available() && budget.charge() == 8 && !budget.available());
    }
    budget = {};
    assert(budget.ready_after_warmup() && budget.available() && budget.charge() == 1);
    for (Mode mode : {Mode::off, Mode::on}) {
        signal_value = 0;
        events.clear();
        Reflex r;
        Diagnostics run;
        assert(r.open(d, mode) && run.reset(r, 4));
        assert(r.begin(100, 1) && !r.discard_simulated(100));
        assert(r.mark(100, Stage::simulation_start) && !r.discard_simulated(100));
        assert(r.mark(100, Stage::input_sample) && !r.discard_simulated(100));
        assert(r.mark(100, Stage::simulation_end) && !r.discard_simulated(101));
        const auto emitted = events;
        assert(r.discard_simulated(100) && !r.discard_simulated(100) && events == emitted);
        Trace t{100, 4, {11,12,14,17,18,19,21}};
        assert(!run.record(t) && !r.query(100) && run.summary().simulation.count == 0);
        assert(r.begin(101, 1) && signal_value == 2 && !r.query(100));
        for (unsigned i = 0; i < unsigned(Stage::count); ++i) {
            assert(r.mark(101, Stage(i)));
            if (i >= unsigned(Stage::submit_start)) assert(!r.discard_simulated(101));
        }
        t.frame_id = 101;
        assert(run.record(t) && run.summary().simulation.count == 1 && !r.query(100));
        assert(r.close());
        signal_value = 0;
        assert(r.open(d, mode) && r.begin(100, 1));
        for (unsigned i = 0; i < unsigned(Stage::count); ++i) assert(r.mark(100, Stage(i)));
        assert(r.query(100) && r.close());
    }
    // A discarded ID remains spent even when it never reached submission.
    d.marker = ignore_marker;
    Reflex r;
    signal_value = 0;
    assert(r.open(d, Mode::on) && r.begin(100, 1));
    for (unsigned i = 0; i < unsigned(Stage::submit_start); ++i) assert(r.mark(100, Stage(i)));
    assert(r.discard_simulated(100) && !r.begin(100, 1) && !r.available() && r.close());
    signal_value = 0;
    assert(r.open(d, Mode::off));
    constexpr uint64_t full = 100 + RecoveryBudget::slots;
    for (uint64_t id = 100; id <= full; ++id) {
        assert(r.begin(id, 1));
        for (unsigned i = 0; i < unsigned(Stage::submit_start); ++i) assert(r.mark(id, Stage(i)));
        assert(r.discard_simulated(id) == (id < full));
        assert(!r.query(100) && !r.query(id));
    }
    assert(!r.begin(full + 1, 1) && !r.available() && r.close());
}

static void reservations(Device d) {
    Reflex r;
    bool expired = true;
    assert(!r.begin(98, 1, &expired) && !expired && !r.choose_unmarked(98, 100));
    for (Mode mode : {Mode::off, Mode::on}) {
        signal_value = 0;
        events.clear();
        assert(r.open(d, mode) && !r.choose_unmarked(0, 100));
        expired = true;
        assert(r.begin(98, 1, &expired) && !expired);
        const auto paced = events;
        assert(!r.choose_unmarked(97, 100) && !r.choose_unmarked(99, 100));
        assert(!r.choose_unmarked(98, 0) && !r.choose_unmarked(98, 97));
        assert(!r.choose_unmarked(98, UINT64_MAX));
        assert(r.choose_unmarked(98, 100) && !r.choose_unmarked(98, 101));
        assert(!r.choose_unmarked(100, 101) && events == paced && signal_value == 1);
        for (unsigned i = 0; i < unsigned(Stage::submit_start); ++i) assert(r.mark(100, Stage(i)));
        assert(!r.discard_simulated(98) && r.discard_simulated(100));
        assert(!r.choose_unmarked(100, 101) && !r.query(100));
        assert(r.begin(101, 1) && r.choose_unmarked(101, 101) && signal_value == 2);
        for (unsigned i = 0; i < unsigned(Stage::count); ++i) assert(r.mark(101, Stage(i)));
        assert(!r.query(100) && r.close());
    }
    // A completed frame must use the chosen ID for every marker and report.
    signal_value = 0;
    Diagnostics run;
    assert(r.open(d, Mode::on) && run.reset(r, 4));
    assert(r.begin(98, 1) && r.choose_unmarked(98, 100));
    for (unsigned i = 0; i < unsigned(Stage::count); ++i) assert(r.mark(100, Stage(i)));
    Trace t{98, 4, {11,12,14,17,18,19,21}};
    assert(!run.record(t) && !r.choose_unmarked(100, 101));
    t.frame_id = 100;
    assert(run.record(t) && r.query(100) && r.close());
    // A caller that marks directly can no longer choose, even before input sampling.
    signal_value = 0;
    assert(r.open(d, Mode::on) && r.begin(100, 1) && r.mark(100, Stage::simulation_start));
    assert(!r.choose_unmarked(100, 101) && r.mark(100, Stage::input_sample));
    assert(r.mark(100, Stage::simulation_end) && r.discard_simulated(100) && r.close());
    for (uint64_t stale : {98, 99, 100}) {
        signal_value = 0;
        assert(r.open(d, Mode::on) && r.begin(98, 1) && r.choose_unmarked(98, 100));
        for (unsigned i = 0; i < unsigned(Stage::submit_start); ++i) assert(r.mark(100, Stage(i)));
        assert(r.discard_simulated(100));
        expired = true;
        assert(!r.begin(stale, 1, &expired) && !expired && signal_value == 1 && r.close());
    }
    signal_value = 0;
    assert(r.open(d, Mode::on) && r.begin(98, 1));
    r.observe_device_result(d.device, VK_ERROR_DEVICE_LOST);
    assert(!r.choose_unmarked(98, 100));
    assert(r.close_after_device_loss(d.device, Reflex::HostAccess::quiescent));
}

static void wait_failures(Device d) {
    Reflex r;
    bool expired;
    signal_value = 0;
    for (uint64_t ns : {0, 50000001}) {
        expired = true;
        assert(r.open(d, Mode::on) && !r.begin(100, ns, &expired));
        assert(!expired && !signal_value && !r.available() && r.close());
    }
    for (auto result : {VK_TIMEOUT, VK_ERROR_UNKNOWN}) {
        signal_value = 0;
        events.clear();
        sleep_result = result;
        expired = true;
        assert(r.open(d, Mode::on) && !r.begin(100, 1, &expired));
        assert(!expired && !r.available() && r.close());
        assert((events == std::vector<int>{11,20,10,10}));
        sleep_result = VK_SUCCESS;

        signal_value = 0;
        events.clear();
        wait_result = result;
        expired = result != VK_TIMEOUT;
        assert(r.open(d, Mode::on) && !r.begin(100, 1, &expired));
        assert(expired == (result == VK_TIMEOUT) && !r.available());
        assert(!r.choose_unmarked(100, 101) && !r.close());
        wait_result = VK_SUCCESS;
        assert(r.close() && expired == (result == VK_TIMEOUT));
        assert((events == std::vector<int>{11,20,21,10,21,21,10}));
    }
    signal_value = 0;
    wait_result = VK_ERROR_DEVICE_LOST;
    expired = true;
    assert(r.open(d, Mode::on) && !r.begin(100, 1, &expired));
    assert(!expired && r.device_lost() && !r.close());
    assert(r.close_after_device_loss(d.device, Reflex::HostAccess::quiescent));
    wait_result = VK_SUCCESS;
}

static void vulkan() {
    Device d{reinterpret_cast<VkDevice>(1), reinterpret_cast<VkSwapchainKHR>(2),
             reinterpret_cast<VkSemaphore>(3), configure, pace, poll, mark, timings,
             2, true, true, true, true, true, true};
    VkPresentModeKHR mode = VK_PRESENT_MODE_FIFO_KHR;
    VkLatencySurfaceCapabilitiesNV caps{VK_STRUCTURE_TYPE_LATENCY_SURFACE_CAPABILITIES_NV,
                                        nullptr, 1, &mode};
    assert(allows_latency(caps, mode) && !allows_latency(caps, VK_PRESENT_MODE_MAILBOX_KHR));
    Reflex r;
    for (auto flag : {&Device::latency_swapchain, &Device::present_id_enabled,
                      &Device::timeline_enabled, &Device::single_device,
                      &Device::single_real_present, &Device::live_simulation_hooks}) {
        auto bad = d;
        bad.*flag = false;
        assert(!r.open(bad, Mode::on));
    }
    auto bad = d;
    bad.enabled_revision = 1;
    assert(!r.open(bad, Mode::on));
    bad = d;
    bad.timings = nullptr;
    assert(!r.open(bad, Mode::on) && events.empty());
    assert(r.open(d, Mode::off) && r.available() && !r.open(d, Mode::on));
    assert(r.begin(100, 1000000) && !r.click(100));
    for (unsigned i = 0; i < unsigned(Stage::count); ++i) {
        assert(r.mark(100, Stage(i)));
        if (Stage(i) == Stage::input_sample) assert(r.click(100));
    }
    assert((events == std::vector<int>{10,20,21,0,6,7,1,2,3,4,5}));
    assert(r.set_mode(Mode::on) && events.back() == 11);
    assert(r.set_mode(Mode::boost) && events.back() == 12);
    assert(r.begin(101, 1000000));
    auto report = r.query(100);
    assert(report && report->gpu_render_us == 300 && !report->driver_us && !report->os_queue_us);
    assert(!r.query(99) && !r.query(101));
    assert(!r.mark(101, Stage::present_start) && !r.available() && events.back() == 10);
    assert(!r.set_mode(Mode::on) && r.close() && r.close());
    reject = true;
    assert(!r.open(d, Mode::on) && r.close() && events.back() == 10);
    reject = false;
    wait_failures(d);
    reservations(d);
    signal_value = 0;
    assert(r.open(d, Mode::on) && r.begin(100, 1) && !r.mark(101, Stage::simulation_start));
    assert(!r.available() && r.close());
    for (unsigned i = 0; i < unsigned(Stage::count); ++i) {
        signal_value = 0;
        assert(r.open(d, Mode::on) && r.begin(100, 1));
        for (unsigned j = 0; j < i; ++j) assert(r.mark(100, Stage(j)));
        assert(!r.mark(100, Stage(i + 1)) && !r.available() && r.close());
    }
    signal_value = 0;
    assert(r.open(d, Mode::off) && r.begin(100, 1));
    for (unsigned i = 0; i < unsigned(Stage::count); ++i) assert(r.mark(100, Stage(i)));
    assert(!r.begin(100, 1) && !r.available() && r.close());
    diagnostics(d);
    timed_recovery();
    discard_simulation(d);
}
#endif

int main() {
    static_assert(version == 1);
    clocks();
    temporal(2);
    temporal(3);
#ifdef QR_LATENCY_VULKAN
    vulkan();
#endif
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("g++"), "External C++ lab required")
class LatencyTests(unittest.TestCase):
    def build_and_run(self, *flags):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="latency-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            (work / "fixture.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
            runner = work / "test.exe"
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", include,
                            *flags, "fixture.cpp", "-o", runner], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([runner], cwd=work, env=env, check=True, timeout=15)

    def test_cpu_and_temporal(self):
        self.build_and_run()

    @unittest.skipUnless(os.environ.get("QUADRAY_VULKAN_INCLUDE"), "External Vulkan headers required")
    def test_reflex_with_synthetic_dispatch(self):
        self.build_and_run("-DQR_LATENCY_VULKAN", "-I", os.environ["QUADRAY_VULKAN_INCLUDE"])
