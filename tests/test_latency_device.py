# SPDX-License-Identifier: GPL-2.0-or-later
"""Vulkan creation and retirement with synthetic dispatch only."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include <chrono>
struct FixtureClock {
    using time_point = std::chrono::steady_clock::time_point;
    inline static time_point stamp{};
    static time_point now() noexcept { return stamp; }
};
#define QR_LATENCY_TEST_CLOCK FixtureClock
#include "latency_device.hpp"
#include <cassert>
using namespace qr::latency;
using namespace std::chrono_literals;

static auto physical = reinterpret_cast<VkPhysicalDevice>(1);
static auto device = reinterpret_cast<VkDevice>(2);
static auto surface = reinterpret_cast<VkSurfaceKHR>(3);
static auto swapchain = reinterpret_cast<VkSwapchainKHR>(4);
static VkSemaphore timeline{}, retiring{};
static uint64_t value;
static bool drained = true, enabled, first_wait;
static VkAllocationCallbacks allocator{};
static VkPhysicalDeviceVulkan11Features tail{};
static VkSwapchainPresentScalingCreateInfoEXT swap_tail{};
static bool has_id = true, has_timeline = true, timeout, fail_open;
static const char *missing = "";
static VkResult device_result{}, swap_result{}, timeline_result{}, modes_result{};
static VkResult count_result{}, enable_result{}, disable_result{}, sleep_result{}, wait_result{};
static uint32_t count = 2, returned = 2;
static unsigned queries, devices, surfaces, allocated, destroyed, swaps;
static unsigned dispatches, markers, reports;

static VKAPI_ATTR void VKAPI_CALL features(VkPhysicalDevice p, VkPhysicalDeviceFeatures2 *q) {
    ++queries;
    assert(p == physical && q->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2);
    auto *t = static_cast<VkPhysicalDeviceTimelineSemaphoreFeatures *>(q->pNext);
    auto *id = static_cast<VkPhysicalDevicePresentIdFeaturesKHR *>(t->pNext);
    assert(t->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES);
    assert(id->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRESENT_ID_FEATURES_KHR && !id->pNext);
    t->timelineSemaphore = has_timeline;
    id->presentId = has_id;
}

static VKAPI_ATTR VkResult VKAPI_CALL create_device(VkPhysicalDevice p, const VkDeviceCreateInfo *c,
                                                   const VkAllocationCallbacks *a, VkDevice *out) {
    ++devices;
    assert(p == physical && !a && c->enabledExtensionCount == 3);
    assert(!std::strcmp(c->ppEnabledExtensionNames[0], VK_KHR_SWAPCHAIN_EXTENSION_NAME));
    assert(!std::strcmp(c->ppEnabledExtensionNames[1], VK_KHR_PRESENT_ID_EXTENSION_NAME));
    assert(!std::strcmp(c->ppEnabledExtensionNames[2], VK_NV_LOW_LATENCY_2_EXTENSION_NAME));
    auto *t = static_cast<const VkPhysicalDeviceTimelineSemaphoreFeatures *>(c->pNext);
    auto *id = static_cast<const VkPhysicalDevicePresentIdFeaturesKHR *>(t->pNext);
    assert(t->timelineSemaphore && id->presentId && id->pNext == &tail);
    if (device_result == VK_SUCCESS) *out = device;
    return device_result;
}

static VKAPI_ATTR VkResult VKAPI_CALL modes(VkPhysicalDevice p, const VkPhysicalDeviceSurfaceInfo2KHR *in,
                                           VkSurfaceCapabilities2KHR *out) {
    ++surfaces;
    assert(p == physical && in->surface == surface);
    auto *caps = static_cast<VkLatencySurfaceCapabilitiesNV *>(out->pNext);
    assert(caps->sType == VK_STRUCTURE_TYPE_LATENCY_SURFACE_CAPABILITIES_NV);
    if (!caps->pPresentModes) {
        caps->presentModeCount = count;
        return count_result;
    }
    assert(caps->presentModeCount == 2);
    caps->pPresentModes[0] = VK_PRESENT_MODE_IMMEDIATE_KHR;
    caps->pPresentModes[1] = VK_PRESENT_MODE_FIFO_KHR;
    caps->presentModeCount = returned;
    return modes_result;
}

static VKAPI_ATTR VkResult VKAPI_CALL create_swap(VkDevice d, const VkSwapchainCreateInfoKHR *c,
                                                 const VkAllocationCallbacks *a, VkSwapchainKHR *out) {
    ++swaps;
    auto *latency = static_cast<const VkSwapchainLatencyCreateInfoNV *>(c->pNext);
    assert(d == device && c->surface == surface && c->presentMode == VK_PRESENT_MODE_FIFO_KHR && !a);
    assert(latency->sType == VK_STRUCTURE_TYPE_SWAPCHAIN_LATENCY_CREATE_INFO_NV);
    assert(latency->latencyModeEnable && latency->pNext == &swap_tail);
    if (swap_result == VK_SUCCESS) *out = swapchain;
    return swap_result;
}

static VKAPI_ATTR VkResult VKAPI_CALL semaphore(VkDevice d, const VkSemaphoreCreateInfo *c,
                                               const VkAllocationCallbacks *a, VkSemaphore *out) {
    auto *type = static_cast<const VkSemaphoreTypeCreateInfo *>(c->pNext);
    assert(d == device && a == &allocator && !retiring && drained);
    assert(allocated == destroyed + unsigned(bool(timeline)));
    assert(type->sType == VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO);
    assert(type->semaphoreType == VK_SEMAPHORE_TYPE_TIMELINE && !type->initialValue);
    if (timeline_result == VK_SUCCESS) {
        retiring = timeline;
        timeline = *out = reinterpret_cast<VkSemaphore>(uintptr_t(100 + ++allocated));
        value = 0;
    }
    return timeline_result;
}
static VKAPI_ATTR void VKAPI_CALL destroy(VkDevice d, VkSemaphore s, const VkAllocationCallbacks *a) {
    assert(d == device && s && a == &allocator && !timeout && drained);
    auto &expected = retiring ? retiring : timeline;
    assert(s == expected);
    expected = {};
    ++destroyed;
}
static VKAPI_ATTR VkResult VKAPI_CALL configure(VkDevice d, VkSwapchainKHR s, const VkLatencySleepModeInfoNV *m) {
    ++dispatches;
    assert(d == device && s == swapchain);
    assert(m && m->sType == VK_STRUCTURE_TYPE_LATENCY_SLEEP_MODE_INFO_NV && !m->pNext);
    assert(!m->minimumIntervalUs && !m->lowLatencyBoost);
    const auto result = !m->lowLatencyMode ? disable_result :
                        fail_open ? VK_ERROR_INITIALIZATION_FAILED : enable_result;
    if (result == VK_SUCCESS) enabled = m->lowLatencyMode;
    return result;
}
static VKAPI_ATTR VkResult VKAPI_CALL pace(VkDevice d, VkSwapchainKHR chain, const VkLatencySleepInfoNV *s) {
    ++dispatches;
    assert(d == device && chain == swapchain && !retiring && drained);
    assert(s->signalSemaphore == timeline && s->value == ++value);
    drained = sleep_result != VK_SUCCESS;
    first_wait = true;
    return sleep_result;
}
static VKAPI_ATTR VkResult VKAPI_CALL poll(VkDevice d, const VkSemaphoreWaitInfo *w, uint64_t ns) {
    ++dispatches;
    assert(d == device && !drained && !retiring && ns == (first_wait ? 1000u : 0u));
    first_wait = false;
    assert(*w->pSemaphores == timeline && *w->pValues == value);
    const auto result = timeout ? VK_TIMEOUT : wait_result;
    drained = result == VK_SUCCESS;
    return result;
}
static VKAPI_ATTR void VKAPI_CALL marker(VkDevice, VkSwapchainKHR, const VkSetLatencyMarkerInfoNV *) {
    ++markers;
}
static VKAPI_ATTR void VKAPI_CALL timings(VkDevice, VkSwapchainKHR, VkGetLatencyMarkerInfoNV *info) {
    ++reports;
    info->timingCount = 0;
}
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL load(VkDevice d, const char *name) {
    assert(d == device);
    if (!std::strcmp(name, missing)) return nullptr;
    if (!std::strcmp(name, "vkSetLatencySleepModeNV")) return PFN_vkVoidFunction(configure);
    if (!std::strcmp(name, "vkLatencySleepNV")) return PFN_vkVoidFunction(pace);
    if (!std::strcmp(name, "vkWaitSemaphores")) return PFN_vkVoidFunction(poll);
    if (!std::strcmp(name, "vkSetLatencyMarkerNV")) return PFN_vkVoidFunction(marker);
    if (!std::strcmp(name, "vkGetLatencyTimingsNV")) return PFN_vkVoidFunction(timings);
    if (!std::strcmp(name, "vkCreateSemaphore")) return PFN_vkVoidFunction(semaphore);
    if (!std::strcmp(name, "vkDestroySemaphore")) return PFN_vkVoidFunction(destroy);
    assert(false);
    return nullptr;
}

int main() {
    VkExtensionProperties ext[] = {{VK_NV_LOW_LATENCY_2_EXTENSION_NAME, 1},
                                   {VK_KHR_PRESENT_ID_EXTENSION_NAME, 1}};
    LatencyProbe probe{physical, VK_API_VERSION_1_2, true, ext, 2, features, modes};
    const char *names[] = {VK_KHR_SWAPCHAIN_EXTENSION_NAME, VK_KHR_PRESENT_ID_EXTENSION_NAME};
    tail.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES;
    VkDeviceCreateInfo stock{};
    stock.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
    stock.pNext = &tail;
    stock.enabledExtensionCount = 1;
    stock.ppEnabledExtensionNames = names;
    VkDevice out{};
    LatencyDevice host;
    auto attempt = [&] { return host.try_create(probe, create_device, load, stock, nullptr, out); };
    assert(!attempt());
    ext[0].specVersion = 2;
    probe.count = 1;
    assert(!attempt());
    probe.count = 2;
    probe.api_version = VK_API_VERSION_1_1;
    assert(!attempt());
    probe.api_version = VK_API_VERSION_1_2;
    probe.surface_capabilities2_enabled = false;
    assert(!attempt());
    probe.surface_capabilities2_enabled = true;
    VkPhysicalDeviceVulkan12Features duplicate{};
    duplicate.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES;
    stock.pNext = &duplicate;
    assert(!attempt() && !queries);
    stock.pNext = &tail;
    has_timeline = false;
    assert(!attempt());
    has_timeline = true;
    has_id = false;
    assert(!attempt() && !devices && !out && !host.ready());
    has_id = true;
    device_result = VK_ERROR_FEATURE_NOT_PRESENT;
    assert(attempt() == device_result && !out && !host.ready());
    device_result = VK_SUCCESS;
    missing = "vkWaitSemaphores";
    LatencyDevice partial;
    assert(partial.try_create(probe, create_device, load, stock, nullptr, out) == VK_SUCCESS);
    assert(out == device && !partial.ready());
    missing = "";
    out = {};
    stock.enabledExtensionCount = 2;
    assert(attempt() == VK_SUCCESS && host.ready() && out == device);
    assert(stock.pNext == &tail && !tail.pNext && stock.ppEnabledExtensionNames == names);

    LatencySession session;
    LatencyRoute route{true, true, false};
    VkSwapchainKHR chain{};
    VkSwapchainCreateInfoKHR swap{};
    swap_tail.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_SCALING_CREATE_INFO_EXT;
    swap.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR;
    swap.pNext = &swap_tail;
    swap.surface = surface;
    swap.presentMode = VK_PRESENT_MODE_MAILBOX_KHR;
    auto open = [&] { return session.try_create(host, route, Mode::on, create_swap, swap,
                                                nullptr, &allocator, chain); };
    assert(!open());
    route.live_simulation_hooks = true;
    swap.oldSwapchain = swapchain;
    assert(!open() && !surfaces);
    swap.oldSwapchain = {};
    assert(!open() && surfaces == 2);
    swap.presentMode = VK_PRESENT_MODE_FIFO_KHR;
    count_result = VK_ERROR_SURFACE_LOST_KHR;
    assert(open() == count_result && surfaces == 3 && !chain);
    count_result = VK_SUCCESS;
    modes_result = VK_ERROR_OUT_OF_HOST_MEMORY;
    assert(open() == modes_result && surfaces == 5 && !chain);
    modes_result = VK_SUCCESS;
    count = 0;
    assert(!open());
    count = UINT32_MAX;
    assert(!open());
    count = 2;
    modes_result = VK_INCOMPLETE;
    assert(!open());
    modes_result = VK_SUCCESS;
    returned = 3;
    assert(!open() && !allocated && !swaps);
    returned = 2;
    timeline_result = VK_ERROR_OUT_OF_HOST_MEMORY;
    assert(open() == timeline_result && !chain && !swaps && !destroyed);
    timeline_result = VK_SUCCESS;
    swap_result = VK_ERROR_INITIALIZATION_FAILED;
    assert(open() == swap_result && destroyed == 1 && !chain);
    swap_result = VK_SUCCESS;
    fail_open = true;
    assert(open() == VK_SUCCESS && chain == swapchain && !session.reflex().available());
    assert(session.close() && destroyed == 2);
    chain = {};
    fail_open = false;
    assert(open() == VK_SUCCESS && chain == swapchain && session.reflex().available());
    assert(swap.pNext == &swap_tail && !swap_tail.pNext && !open());
    using Access = Reflex::HostAccess;
    using Recovery = LatencySession::Recovery;
    auto &now = FixtureClock::stamp;
    auto recover = [&](LatencySession::Ticket ticket, Mode mode = Mode::on) {
        return session.recover_timeout(ticket, device, chain, mode, Access::quiescent);
    };
    const auto other = reinterpret_cast<VkDevice>(6);
    const auto retired = session.ticket();
    timeout = true;
    assert(!session.reflex().begin(1, 1000) && !session.close() && destroyed == 2);
    assert(recover(retired) == Recovery::rejected);
    session.reflex().observe_device_result(device, VK_TIMEOUT);
    session.reflex().observe_device_result(other, VK_ERROR_DEVICE_LOST);
    assert(!session.reflex().device_lost());
    assert(!session.close_after_device_loss(device, Access::quiescent) && destroyed == 2);
    timeout = false;
    assert(session.close() && session.close() && destroyed == 3 && allocated == destroyed);

    // A transient failure disabling pacing still requires an ordinary retry.
    chain = {};
    assert(open() == VK_SUCCESS);
    disable_result = VK_ERROR_OUT_OF_HOST_MEMORY;
    assert(!session.close() && !session.reflex().device_lost());
    assert(!session.close_after_device_loss(device, Access::quiescent) && destroyed == 3);
    disable_result = VK_SUCCESS;
    assert(session.close() && session.close() && destroyed == 4);

    auto retire_lost = [&] {
        const auto calls = dispatches;
        const auto prior = destroyed;
        assert(session.reflex().device_lost() && !session.reflex().available());
        assert(recover(session.ticket()) == Recovery::rejected);
        assert(!session.close() && !session.close());
        assert(!session.close_after_device_loss(other, Access::quiescent));
        assert(!session.close_after_device_loss(device, Access::busy) && destroyed == prior);
        drained = true; // Confirmed loss and quiescence allow retirement without a signal.
        assert(session.close_after_device_loss(device, Access::quiescent));
        assert(session.close_after_device_loss(device, Access::quiescent) && session.close());
        assert(!session.reflex().device_lost() && calls == dispatches);
        assert(destroyed == prior + 1 && allocated == destroyed);
        chain = {};
    };
    chain = {};
    assert(open() == VK_SUCCESS);
    wait_result = VK_ERROR_DEVICE_LOST;
    const auto before_wait = dispatches;
    assert(!session.reflex().begin(1, 1000) && dispatches == before_wait + 2);
    retire_lost();
    wait_result = VK_SUCCESS;
    // The retry of a timed-out sleep can be the first call to observe loss.
    assert(open() == VK_SUCCESS);
    timeout = true;
    assert(!session.reflex().begin(1, 1000) && !session.reflex().device_lost());
    timeout = false;
    wait_result = VK_ERROR_DEVICE_LOST;
    assert(!session.close());
    retire_lost();
    wait_result = VK_SUCCESS;
    assert(open() == VK_SUCCESS);
    disable_result = VK_ERROR_DEVICE_LOST;
    assert(!session.close());
    retire_lost();
    disable_result = VK_SUCCESS;
    assert(open() == VK_SUCCESS);
    sleep_result = VK_ERROR_DEVICE_LOST;
    assert(!session.reflex().begin(1, 1000));
    retire_lost();
    sleep_result = VK_SUCCESS;
    enable_result = VK_ERROR_DEVICE_LOST;
    assert(open() == VK_SUCCESS);
    retire_lost();
    enable_result = VK_SUCCESS;
    assert(open() == VK_SUCCESS);
    session.reflex().observe_device_result(device, VK_ERROR_DEVICE_LOST);
    retire_lost();

    auto &r = session.reflex();
    auto expire = [&](uint64_t id) {
        timeout = true;
        bool expired = false;
        assert(!r.begin(id, 1000, &expired) && expired && !r.available());
    };
    auto finish = [&] {
        assert(session.close() && allocated == destroyed && !timeline && !retiring);
        chain = {};
    };
    assert(open() == VK_SUCCESS);
    auto ticket = session.ticket();
    assert(recover(ticket) == Recovery::rejected && r.available());
    Diagnostics run;
    assert(run.reset(r, 1));
    assert(r.begin(1, 1000) && r.mark(1, Stage::simulation_start));
    assert(r.mark(1, Stage::input_sample) && r.mark(1, Stage::simulation_end));
    assert(r.discard_simulated(1));
    expire(2);
    const auto calls = dispatches;
    const auto foreign = reinterpret_cast<VkSwapchainKHR>(7);
    LatencySession another;
    assert(recover({&another, ticket.generation}) == Recovery::rejected);
    assert(recover(retired) == Recovery::rejected); // Same raw device and swapchain handles.
    assert(session.recover_timeout(ticket, other, chain, Mode::on, Access::quiescent) == Recovery::rejected);
    assert(session.recover_timeout(ticket, device, foreign, Mode::on, Access::quiescent) == Recovery::rejected);
    assert(session.recover_timeout(ticket, device, chain, Mode::on, Access::busy) == Recovery::rejected);
    assert(recover(ticket, static_cast<Mode>(9)) == Recovery::rejected && dispatches == calls);
    const auto creations = swaps;
    uint64_t id = 2;
    for (Mode mode : {Mode::off, Mode::on}) {
        const auto old = timeline;
        const auto before = destroyed;
        const auto initial = dispatches;
        assert(recover(ticket, mode) == Recovery::pending && !r.available());
        assert(dispatches == initial + 1); // Immediate even on a newly replaced timeline.
        assert(timeline == old && destroyed == before && !r.begin(id + 1, 1000));
        timeout = false;
        for (unsigned i = 0; i < 32; ++i) assert(recover(ticket, mode) == Recovery::pending);
        now += 11999us;
        assert(recover(ticket, mode) == Recovery::pending);
        assert(recover(retired) == Recovery::rejected);
        assert(session.recover_timeout(ticket, device, foreign, mode, Access::quiescent) == Recovery::rejected);
        assert(session.recover_timeout(ticket, device, chain, mode, Access::busy) == Recovery::rejected);
        assert(dispatches == initial + 1 && timeline == old && destroyed == before);
        now += 1us;
        assert(recover(ticket, mode) == Recovery::reopened && r.available());
        assert(enabled == (mode == Mode::on) && timeline != old && swaps == creations);
        assert(destroyed == before + 1 && !value && !run.poll() && run.reset(r, 1));
        assert(!r.query(1) && !r.query(2) && !r.query(id) && !reports);
        ++id;
        assert(r.begin(id, 1000) && value == 1);
        const auto before_mark = markers;
        for (unsigned i = 0; i < unsigned(Stage::count); ++i) assert(r.mark(id, Stage(i)));
        assert(markers == before_mark + unsigned(Stage::count));
        expire(++id);
        assert(recover(ticket) == Recovery::rejected);
        ticket = session.ticket();
    }
    timeout = false;
    assert(recover(ticket) == Recovery::reopened);
    for (unsigned i = 0; i < RecoveryBudget::limit; ++i) {
        ticket = session.ticket();
        expire(++id);
        timeout = false;
        assert(recover(ticket) == Recovery::reopened);
    }
    assert(!r.begin(id, 1000) && !value); // Preserve the expired ID watermark.
    finish();
    assert(recover(ticket) == Recovery::rejected);

    // A long gap allows one poll, with no catch-up burst. The eighth can still succeed.
    static_assert(LatencySession::drain_polls == 8);
    for (bool signal : {false, true}) {
        assert(open() == VK_SUCCESS);
        ticket = session.ticket();
        timeout = true;
        assert(!r.begin(1, 1000)); // No optional expiry output.
        const auto initial = dispatches;
        for (unsigned i = 1; i < LatencySession::drain_polls; ++i) {
            assert(recover(ticket) == Recovery::pending);
            assert(recover(ticket) == Recovery::pending && dispatches == initial + i);
            now += i == 1 ? 120ms : 12ms;
        }
        timeout = !signal;
        if (signal) {
            assert(recover(ticket) == Recovery::reopened && r.available());
        } else {
            assert(recover(ticket) == Recovery::failed && dispatches == initial + 8);
            assert(!session.close()); // Teardown still polls the outstanding signal.
            timeout = false;
            assert(recover(ticket) == Recovery::rejected);
        }
        finish();
    }

    // Shutdown and loss cancel recovery immediately, even inside the interval.
    assert(open() == VK_SUCCESS);
    expire(1);
    assert(recover(session.ticket()) == Recovery::pending);
    const auto before_close = dispatches;
    assert(!session.close() && recover(session.ticket()) == Recovery::rejected);
    assert(dispatches == before_close + 1);
    timeout = false;
    finish();

    assert(open() == VK_SUCCESS);
    expire(1);
    assert(recover(session.ticket()) == Recovery::pending);
    timeout = false;
    r.observe_device_result(device, VK_ERROR_DEVICE_LOST);
    retire_lost();
    assert(open() == VK_SUCCESS);
    wait_result = VK_ERROR_OUT_OF_HOST_MEMORY;
    assert(!r.begin(1, 1000) && recover(session.ticket()) == Recovery::rejected);
    wait_result = VK_SUCCESS;
    finish();
    for (auto *failure : {&wait_result, &disable_result, &timeline_result, &enable_result}) {
        for (auto error : {VK_ERROR_OUT_OF_HOST_MEMORY, VK_ERROR_DEVICE_LOST}) {
            assert(open() == VK_SUCCESS);
            ticket = session.ticket();
            expire(1);
            timeout = false;
            *failure = error;
            assert(recover(ticket) == Recovery::failed && !r.available());
            assert(recover(session.ticket()) == Recovery::rejected);
            *failure = VK_SUCCESS;
            if (error == VK_ERROR_DEVICE_LOST) retire_lost();
            else finish();
        }
    }
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and os.environ.get("QUADRAY_VULKAN_INCLUDE")
                     and shutil.which("g++"), "External C++ lab and Vulkan headers required")
class LatencyDeviceTests(unittest.TestCase):
    def test_creation_and_retirement(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="latency-device-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            (work / "fixture.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
            runner = work / "test.exe"
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", include,
                            "-DQR_LATENCY_VULKAN", "-DVK_NO_PROTOTYPES", "-I",
                            os.environ["QUADRAY_VULKAN_INCLUDE"], "fixture.cpp", "-o", runner],
                           cwd=work, env=env, check=True, timeout=90)
            subprocess.run([runner], cwd=work, env=env, check=True, timeout=15)
