# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the Vulkan image handoff with synthetic render-owner lookups."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "reconstruction_device.hpp"
#include <algorithm>
#include <cassert>
#include <type_traits>
#include <utility>
using namespace qr::dlss;
using namespace qr::render;
using Role = ReconstructionRole;

template<class T> static T handle(std::uintptr_t index) {
    if constexpr (std::is_pointer_v<T>) return reinterpret_cast<T>(index);
    else return T(index);
}

static constexpr std::uint64_t first = (std::uint64_t{1} << 63) + 71;
static constexpr VkDeviceSize stride = 64 * 1024 * 1024;
static_assert(!std::is_copy_constructible_v<BorrowedImages>);

struct Fixture {
    ReconstructionRoute route;
    Images images;
    std::array<ReconstructionImage, 10> records{};
    unsigned lookups{}, calls{};
    bool missing{}, wrong_id{}, accept = true;

    Fixture(Pass pass, Extent target, Format depth = Format::device_r32f, Extent render = input)
        : route{std::this_thread::get_id(), handle<VkDevice>(1), 3, 43, 21, 2, pass, target},
          images{{first,render,Format::rgba16f}, {first+1,render,depth},
                 {first+2,render,Format::rg16f}, {first+3,render,Format::r8},
                 {first+4,{1,1},Format::r32f}, {first+5,target,Format::rgba16f},
                 {first+6,render,Format::rgba16f}, {first+7,render,Format::rgba16f},
                 {first+8,render,Format::rgba16f}, {first+9,render,Format::r32f},
                 pass == Pass::rr, 21, 2} {
        const auto rgba = VK_FORMAT_R16G16B16A16_SFLOAT;
        const auto scalar = VK_FORMAT_R32_SFLOAT;
        const Role roles[] = {
            pass == Pass::rr ? Role::noisy_radiance : Role::clean_color,
            depth == Format::linear_r32f ? Role::linear_view_depth : Role::forward_device_depth,
            Role::motion, Role::validity, Role::exposure, Role::output,
            Role::diffuse, Role::specular, Role::normal_roughness, Role::specular_distance
        };
        const VkFormat formats[] = {rgba, depth == Format::d32f ? VK_FORMAT_D32_SFLOAT : scalar,
                                    VK_FORMAT_R16G16_SFLOAT, VK_FORMAT_R8_UNORM, scalar,
                                    rgba, rgba, rgba, rgba, scalar};
        for (unsigned i = 0; i < records.size(); ++i) {
            auto &r = records[i];
            r.id = first + i;
            r.role = roles[i];
            r.device = route.device;
            r.lifetime_token = route.lifetime_token;
            r.queue_family = route.queue_family;
            r.frame_id = route.frame_id;
            r.map_generation = route.map_generation;
            r.image = handle<VkImage>(100 + i);
            r.view = handle<VkImageView>(200 + i);
            r.type = VK_IMAGE_TYPE_2D;
            r.view_type = VK_IMAGE_VIEW_TYPE_2D;
            r.format = r.view_format = formats[i];
            const auto size = i == 4 ? Extent{1,1} : i == 5 ? target : render;
            r.extent = {size.width, size.height, 1};
            r.layers = r.mip_levels = 1;
            r.samples = VK_SAMPLE_COUNT_1_BIT;
            r.range = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
            r.usage = r.view_usage = i == 5 ? VK_IMAGE_USAGE_STORAGE_BIT : VK_IMAGE_USAGE_SAMPLED_BIT;
            r.layout = i == 5 ? VK_IMAGE_LAYOUT_GENERAL : VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
            if (r.format == VK_FORMAT_D32_SFLOAT) {
                r.range.aspectMask = VK_IMAGE_ASPECT_DEPTH_BIT;
                r.layout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL;
            }
            r.descriptor = {VK_NULL_HANDLE, r.view, r.layout};
            r.allocation = handle<VkDeviceMemory>(300);
            r.offset = i * stride;
            r.bytes = stride;
            r.allocation_bytes = records.size() * stride;
        }
    }

    static bool lookup(void *context, std::uint64_t id, ReconstructionImage &result) noexcept {
        auto &f = *static_cast<Fixture *>(context);
        ++f.lookups;
        for (const auto &record : f.records) {
            if (record.id != id) continue;
            result = record;
            if (f.wrong_id) ++result.id;
            return !(f.missing && id == first + 9);
        }
        return false;
    }

    static bool consume(void *context, const ReconstructionRoute &route,
                        const BorrowedImages &batch) noexcept {
        auto &f = *static_cast<Fixture *>(context);
        ++f.calls;
        assert(route.pass == f.route.pass && route.output == f.route.output);
        assert(batch.depth_format == f.images.depth.format);
        const ReconstructionImage *slots[] = {
            &batch.color, &batch.depth, &batch.motion, &batch.validity, &batch.exposure,
            &batch.output, &batch.diffuse, &batch.specular, &batch.normal_roughness,
            &batch.specular_distance
        };
        assert(f.lookups == (route.pass == Pass::rr ? 10u : 6u));
        for (unsigned i = 0; i < f.records.size(); ++i) {
            if (i < f.lookups) {
                assert(slots[i]->role == f.records[i].role);
                assert(slots[i]->image == f.records[i].image);
                assert(slots[i]->descriptor.imageView == f.records[i].view);
            } else {
                assert(!slots[i]->image && !slots[i]->view);
            }
        }
        return f.accept;
    }

    bool run() {
        return borrow_reconstruction_images(route, images, {this, lookup, consume});
    }
};

static void negotiated(Pass pass) {
    const bool rr = pass == Pass::rr;
    const Extent hd{1920,1080};
    for (Request request : {Request{performance,true,rr,Quality::dlaa,performance},
                            Request{performance,true,rr,Quality::custom,hd},
                            Request{hd,true,rr,Quality::custom,input}}) {
        Fixture base(pass, request.output, Format::device_r32f, request.render);
        assert(!base.run() && !base.lookups && !base.calls);
        base.route.request = request;
        auto reject = [&](auto change) {
            auto f = base;
            change(f);
            assert(!f.run() && !f.lookups && !f.calls);
        };
        reject([](auto &f) { f.route.request->sr = false; });
        if (rr) reject([](auto &f) { f.route.request->rr = false; });
        reject([](auto &f) { f.route.request->render = {}; });
        reject([](auto &f) { f.route.output = f.images.output.extent = ultra_performance; });
        if (request.quality == Quality::custom)
            reject([](auto &f) { f.route.request->quality = Quality::dlaa; });
        reject([](auto &f) { f.images.output.extent = ultra_performance; });
        reject([&](auto &f) {
            const auto stale = request.render == performance ? input : performance;
            f.images = Fixture(pass, request.output, Format::device_r32f, stale).images;
        });
        reject([&](auto &f) { ++(rr ? f.images.normal_roughness : f.images.motion).extent.width; });
        auto native = base;
        ++native.records[0].extent.height;
        assert(!native.run() && native.lookups == 1 && !native.calls);
        if (!rr) base.route.request->rr = true; // Preflight fallback uses the clean SR batch.
        assert(base.run() && base.calls == 1);
    }
}

int main() {
    negotiated(Pass::sr);
    negotiated(Pass::rr);
    for (Extent target : {performance, ultra_performance}) {
        for (Pass pass : {Pass::sr, Pass::rr}) {
            for (Format depth : {Format::device_r32f, Format::d32f, Format::linear_r32f}) {
                Fixture f(pass, target, depth);
                if (pass == Pass::sr && depth == Format::linear_r32f) {
                    assert(!f.run() && !f.lookups && !f.calls);
                } else {
                    assert(f.run() && f.calls == 1);
                }
            }
        }
    }
    Fixture base(Pass::rr, performance);
    assert(!borrow_reconstruction_images(base.route, base.images, {&base, nullptr, Fixture::consume}));
    assert(!borrow_reconstruction_images(base.route, base.images, {&base, Fixture::lookup, nullptr}));
    assert(!base.lookups && !base.calls);
    auto reject = [&](auto change, bool before_lookup = false) {
        auto f = base;
        change(f);
        assert(!f.run() && !f.calls);
        assert(before_lookup ? !f.lookups : f.lookups > 0);
    };
    reject([](auto &f) { f.route.owner = {}; }, true);
    reject([](auto &f) { f.route.device = {}; }, true);
    reject([](auto &f) { f.route.queue_family = VK_QUEUE_FAMILY_IGNORED; }, true);
    reject([](auto &f) { f.route.lifetime_token = 0; }, true);
    reject([](auto &f) { f.route.pass = Pass::off; }, true);
    reject([](auto &f) { f.route.pass = Pass::sr; }, true);
    reject([](auto &f) { f.route.output = f.images.output.extent = input; }, true);
    reject([](auto &f) { f.route.frame_id = f.images.frame_id = 0; }, true);
    reject([](auto &f) { f.route.map_generation = f.images.map_generation = UINT64_MAX; }, true);
    reject([](auto &f) { ++f.images.frame_id; }, true);
    reject([](auto &f) { ++f.images.map_generation; }, true);
    reject([](auto &f) { f.images.specular.id = f.images.output.id; }, true);
    reject([](auto &f) { f.images.validity.id = 0; }, true);
    reject([](auto &f) { f.images.normal_roughness.format = Format::rg16f; }, true);
    reject([](auto &f) { f.images.exposure.extent = input; }, true);
    reject([](auto &f) { f.missing = true; });
    reject([](auto &f) { f.wrong_id = true; });
    reject([](auto &f) { f.images.color.id = UINT64_MAX; });
    // Swapping the registry keys together with the manifest preserves meaning.
    auto keyed = base;
    std::swap(keyed.records[1].id, keyed.records[9].id);
    std::swap(keyed.images.depth.id, keyed.images.specular_distance.id);
    assert(keyed.run() && keyed.calls == 1);
    // These permutations are indistinguishable by native format and dimensions.
    reject([](auto &f) { std::swap(f.images.depth.id, f.images.specular_distance.id); });
    std::array<std::uint64_t, 4> ids{first, first+6, first+7, first+8};
    while (std::next_permutation(ids.begin(), ids.end())) {
        reject([&](auto &f) {
            f.images.color.id = ids[0];
            f.images.diffuse.id = ids[1];
            f.images.specular.id = ids[2];
            f.images.normal_roughness.id = ids[3];
        });
    }
    reject([](auto &f) { f.images.depth.format = Format::linear_r32f; });
    reject([](auto &f) { f.records[1].role = Role::linear_view_depth; });
    reject([](auto &f) { f.records[0].role = Role::clean_color; });
    Fixture sr(Pass::sr, performance);
    sr.records[0].role = Role::noisy_radiance;
    assert(!sr.run() && sr.lookups && !sr.calls);
    for (unsigned i = 0; i < base.records.size(); ++i)
        reject([i](auto &f) { f.records[i].role = Role::unknown; });
    reject([](auto &f) { --f.records[1].frame_id; });
    reject([](auto &f) { ++f.records[2].map_generation; });
    reject([](auto &f) { --f.records[3].lifetime_token; });
    reject([](auto &f) { f.records[4].device = handle<VkDevice>(2); });
    reject([](auto &f) { ++f.records[5].queue_family; });
    reject([](auto &f) { f.records[6].image = {}; });
    reject([](auto &f) { f.records[7].view = f.records[7].descriptor.imageView = {}; });
    reject([](auto &f) { f.records[8].type = VK_IMAGE_TYPE_3D; });
    reject([](auto &f) { f.records[9].view_type = VK_IMAGE_VIEW_TYPE_2D_ARRAY; });
    reject([](auto &f) { f.records[0].mip_levels = 2; });
    reject([](auto &f) { f.records[1].layers = 2; });
    reject([](auto &f) { f.records[2].samples = VK_SAMPLE_COUNT_2_BIT; });
    reject([](auto &f) { f.records[3].extent.depth = 2; });
    reject([](auto &f) { f.records[4].extent.width = 2; });
    reject([](auto &f) { f.records[5].extent.height = input.height; });
    reject([](auto &f) { f.records[6].format = f.records[6].view_format = VK_FORMAT_R32_SFLOAT; });
    reject([](auto &f) { f.records[7].view_format = VK_FORMAT_R32_SFLOAT; });
    reject([](auto &f) { f.records[8].range.baseMipLevel = 1; });
    reject([](auto &f) { f.records[9].range.layerCount = 2; });
    reject([](auto &f) { f.records[1].range.aspectMask = VK_IMAGE_ASPECT_DEPTH_BIT; });
    reject([](auto &f) { f.records[0].usage = VK_IMAGE_USAGE_STORAGE_BIT; });
    reject([](auto &f) { f.records[5].usage = f.records[5].view_usage = VK_IMAGE_USAGE_SAMPLED_BIT; });
    reject([](auto &f) { f.records[4].view_usage = 0; });
    reject([](auto &f) { f.records[5].descriptor.imageView = f.records[0].view; });
    reject([](auto &f) { f.records[0].descriptor.imageLayout = VK_IMAGE_LAYOUT_GENERAL; });
    reject([](auto &f) {
        f.records[5].layout = f.records[5].descriptor.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    });
    reject([](auto &f) {
        f.records[1].layout = f.records[1].descriptor.imageLayout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL;
    });
    reject([](auto &f) { f.records[5].image = f.records[0].image; });
    reject([](auto &f) { f.records[9].view = f.records[9].descriptor.imageView = f.records[1].view; });
    reject([](auto &f) { f.records[0].allocation = {}; });
    reject([](auto &f) { f.records[1].bytes = 0; });
    reject([](auto &f) { --f.records[5].offset; });
    reject([](auto &f) { ++f.records[5].offset; });
    reject([](auto &f) { f.records[9].offset = 0; });
    reject([](auto &f) { ++f.records[0].allocation_bytes; });
    reject([](auto &f) { ++f.records[9].bytes; });
    reject([](auto &f) {
        f.records[0].allocation_bytes = UINT64_MAX;
        f.records[0].offset = UINT64_MAX - stride + 1;
        f.records[0].allocation = handle<VkDeviceMemory>(400);
    });

    auto separate = base;
    separate.records[5].allocation = handle<VkDeviceMemory>(400);
    separate.records[5].offset = 0;
    separate.records[0].layout = separate.records[0].descriptor.imageLayout = VK_IMAGE_LAYOUT_GENERAL;
    assert(separate.run() && separate.calls == 1);
    base.accept = false;
    assert(!base.run() && base.calls == 1);
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and os.environ.get("QUADRAY_VULKAN_INCLUDE")
                     and shutil.which("g++"), "External C++ lab and Vulkan headers required")
class ReconstructionDeviceTests(unittest.TestCase):
    def test_borrow_images(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="reconstruction-device-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            (work / "fixture.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
            runner = work / "test.exe"
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", include,
                            "-DVK_NO_PROTOTYPES", "-I", os.environ["QUADRAY_VULKAN_INCLUDE"],
                            "fixture.cpp", "-o", runner], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([runner], cwd=work, env=env, check=True, timeout=15)
