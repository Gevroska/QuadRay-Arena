# SPDX-License-Identifier: GPL-2.0-or-later
"""Check optional Vulkan extension discovery before instance and device creation."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "reconstruction_startup.hpp"
#include <array>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <initializer_list>
#include <string>
#include <string_view>

using namespace qr::render;
using qr::dlss::Pass;
using Status = ReconstructionExtensionStatus;
using Sink = ReconstructionExtensionSink;
constexpr std::initializer_list<std::string_view> both = {"VK_QR_shared", "VK_QR_sr", "VK_QR_rr"};

struct Fixture {
    ReconstructionStartup startup;
    VkExtensionProperties inventory[4] = {
        {"VK_QR_host", 2}, {"VK_QR_shared", 1}, {"VK_QR_sr", 1}, {"VK_QR_rr", 1}
    };
    const char *enabled[1] = {"VK_QR_host"};
    char shared[32] = "VK_QR_shared";
    std::string calls;
    VkPhysicalDevice expected{};
    Pass fail = Pass::off;
    const char *reject{};

    static bool instance(void *ctx, Pass pass, Sink &sink) noexcept {
        auto &f = *static_cast<Fixture *>(ctx);
        f.calls += pass == Pass::sr ? 's' : 'r';
        return f.discover(pass, sink);
    }

    static bool device(void *ctx, Pass pass, VkPhysicalDevice gpu, Sink &sink) noexcept {
        auto &f = *static_cast<Fixture *>(ctx);
        assert(gpu && gpu == f.expected);
        f.calls += pass == Pass::sr ? 'S' : 'R';
        return f.discover(pass, sink);
    }

    bool discover(Pass pass, Sink &sink) {
        assert(pass == Pass::sr || pass == Pass::rr);
        assert(sink.add(enabled[0], 2));
        assert(sink.add(shared) && sink.add(shared, 1));
        assert(sink.add(pass == Pass::sr ? "VK_QR_sr" : "VK_QR_rr"));
        if (pass == Pass::rr && reject) {
            assert(!sink.add(reject, 3));
            return true; // An ignored rejection must still roll back the entire RR request.
        }
        return pass != fail;
    }

    const auto &begin(VkResult result = VK_SUCCESS) {
        return startup.instance({this, instance, device}, {result, inventory, 4}, {enabled, 1});
    }

    const auto &select(std::uintptr_t index, VkResult result = VK_SUCCESS) {
        expected = reinterpret_cast<VkPhysicalDevice>(index);
        return startup.device(expected, {result, inventory, 4}, {enabled, 1});
    }

    void check(const ReconstructionExtensions &r, const char *order, Status sr, Status rr,
               std::initializer_list<std::string_view> names = {}) {
        assert(calls == order && r.sr == sr && r.rr == rr);
        calls.clear();
        assert(r.count() == names.size());
        unsigned i = 0;
        for (auto name : names) {
            assert(r.names()[i] && r.names()[i] == name);
            ++i;
        }
    }
};

static void lifecycle() {
    Fixture f;
    constexpr auto ok = Status::requested;
    constexpr auto skip = Status::prerequisite;
    f.check(f.select(1), "", skip, skip);
    const auto &r = f.begin();
    f.shared[3] = f.inventory[1].extensionName[3] = 'X';
    f.check(r, "sr", ok, ok, both);
    f.shared[3] = f.inventory[1].extensionName[3] = 'Q';

    const auto &d = f.select(1);
    f.shared[3] = f.inventory[1].extensionName[3] = 'X';
    f.check(d, "SR", ok, ok, both);
    f.shared[3] = f.inventory[1].extensionName[3] = 'Q';

    f.fail = Pass::sr;
    f.check(f.select(2), "SR", Status::discovery, ok, {"VK_QR_shared", "VK_QR_rr"});
    f.check(f.select(1, VK_INCOMPLETE), "", Status::inventory, Status::inventory);
    f.fail = Pass::off;
    f.check(f.select(1), "SR", ok, ok, both);
    f.check(f.startup.instance({&f, Fixture::instance, nullptr},
                               {VK_SUCCESS, f.inventory, 4}, {f.enabled, 1}), "sr", ok, ok, both);
    f.check(f.select(2), "", Status::unavailable, Status::unavailable);
    f.check(f.begin(), "sr", ok, ok, both);
    f.startup.reset();
    f.check(f.select(1), "", skip, skip);
    f.check(f.begin(VK_INCOMPLETE), "", Status::inventory, Status::inventory);
    f.check(f.select(1), "", skip, skip);
    f.check(f.startup.instance({}, {VK_SUCCESS, f.inventory, 4}, {}), "",
            Status::unavailable, Status::unavailable);
}

static void rollback() {
    Fixture f;
    constexpr auto ok = Status::requested;
    f.fail = Pass::sr;
    f.check(f.begin(), "sr", Status::discovery, ok, {"VK_QR_shared", "VK_QR_rr"});
    f.fail = Pass::off;
    f.check(f.select(1), "R", Status::prerequisite, ok, {"VK_QR_shared", "VK_QR_rr"});

    for (auto name : {"VK_QR_host", "VK_QR_shared", "VK_QR_absent"}) {
        f.reject = name;
        f.check(f.begin(), "sr", ok, Status::missing, {"VK_QR_shared", "VK_QR_sr"});
        f.check(f.select(1), "S", ok, Status::prerequisite, {"VK_QR_shared", "VK_QR_sr"});
    }
    f.reject = nullptr;
    f.check(f.begin(), "sr", ok, ok, both);
    for (auto name : {"", "QR_invalid", "VK_", "VK_QR-bad", "VK_QR bad"}) {
        f.reject = name;
        f.check(f.select(2), "SR", ok, Status::invalid_name, {"VK_QR_shared", "VK_QR_sr"});
    }
}

static void overflow() {
    std::array<VkExtensionProperties, ReconstructionExtensions::capacity + 1> props{};
    for (unsigned i = 0; i < props.size(); ++i) {
        std::snprintf(props[i].extensionName, VK_MAX_EXTENSION_NAME_SIZE, "VK_QR_%u", i);
        props[i].specVersion = 1;
    }
    auto discover = [](void *ctx, Pass pass, Sink &sink) noexcept {
        auto *items = static_cast<VkExtensionProperties *>(ctx);
        if (pass == Pass::rr) return sink.add(items[0].extensionName);
        for (unsigned i = 0; i < ReconstructionExtensions::capacity; ++i)
            assert(sink.add(items[i].extensionName));
        assert(!sink.add(items[ReconstructionExtensions::capacity].extensionName));
        return true;
    };
    Fixture f;
    f.check(f.startup.instance({props.data(), discover, nullptr},
                               {VK_SUCCESS, props.data(), props.size()}, {}),
            "", Status::capacity, Status::requested, {"VK_QR_0"});
}

int main() {
    lifecycle();
    rollback();
    overflow();
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and os.environ.get("QUADRAY_VULKAN_INCLUDE")
                     and shutil.which("g++"), "External C++ lab and Vulkan headers required")
class ReconstructionStartupTests(unittest.TestCase):
    def test_extension_discovery(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="reconstruction-startup-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            (work / "fixture.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
            runner = work / "test.exe"
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", include,
                            "-DVK_NO_PROTOTYPES", "-I", os.environ["QUADRAY_VULKAN_INCLUDE"],
                            "fixture.cpp", "-o", runner], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([runner], cwd=work, env=env, check=True, timeout=15)
