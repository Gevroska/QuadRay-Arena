# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the actual camera, history and reconstruction contracts with a CPU provider."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


SOURCE = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "reconstruction.hpp"
#include <cassert>
using namespace qr::dlss;

struct Synthetic final : Provider {
    unsigned calls = 0;
    bool reset = false, fail = false;
    Status support(Pass) noexcept override { return Status::ok; }
    bool optimal(Pass, Quality, Extent, Extent &size) noexcept override { size = input; return true; }
    bool configure(Pass, Quality, Extent) noexcept override { return true; }
    void retire(Pass) noexcept override {}
    bool evaluate(Pass pass, const Constants &c, const Images &images) noexcept override {
        assert((pass == Pass::rr) == images.noisy_path_radiance);
        assert(c.frame_id == images.frame_id && c.map_generation == images.map_generation);
        assert(c.world_to_view[2] == 1 && c.view_to_clip[11] == 1);
        assert(c.motion_scale_x == 1.f/1280 && c.motion_scale_y == 1.f/720);
        reset = c.reset;
        ++calls;
        return !fail;
    }
};
static Images images(std::uint64_t id, Extent output, bool rr) {
    return {{1,input,Format::rgba16f}, {2,input,rr ? Format::linear_r32f : Format::device_r32f},
            {3,input,Format::rg16f}, {4,input,Format::r8}, {5,{1,1},Format::r32f},
            {6,output,Format::rgba16f}, {7,input,Format::rgba16f}, {8,input,Format::rgba16f},
            {9,input,Format::rgba16f}, {10,input,Format::r32f}, rr, id, 1};
}

static void exercise(Extent output, bool rr) {
    Synthetic provider;
    qr::render::Reconstruction renderer(&provider);
    auto plan = renderer.configure({output, true, rr});
    assert(plan.pass == (rr ? Pass::rr : Pass::sr));
    float camera[] = {7,8,9, 1,0,0, 0,1,0, 0,0,1, 1,0.5f};
    std::vector<qr::latency::Triangle> moving(1);
    moving[0].key = 23;
    auto begin = [&](unsigned id, bool cut=false) {
        return renderer.begin({id,1,1,1,1024,1,cut}, camera, sizeof(camera), moving);
    };
    assert(begin(1)->temporal.reset);
    auto first = renderer.resolve(1, images(1, output, rr));
    assert(first.upscaled() && first.reconstructed() == rr && provider.reset);
    camera[0] += 1;
    auto second = begin(2);
    assert(second && !second->temporal.reset);
    assert(second->temporal.previous_world_to_clip != second->temporal.world_to_clip);
    assert(renderer.previous_poses().size() == 1 && renderer.previous_poses()[0].vertices[0][3] == 1);
    assert(renderer.resolve(2,images(2,output,rr)).upscaled() && !provider.reset);
    assert(begin(3,true)->temporal.reset);
    assert(!renderer.resolve(3,images(2,output,rr)).upscaled() && provider.calls == 2);
    assert(begin(4)->temporal.reset);
    assert(!renderer.resolve(5,images(5,output,rr)).upscaled());
    assert(begin(6)->temporal.reset);
    provider.fail = true;
    assert(renderer.resolve(6,images(6,output,rr)).status == Status::evaluation);
    assert(!begin(7) && provider.calls == 3);
}
int main() {
    qr::render::Reconstruction absent(nullptr);
    assert(absent.configure({performance,true,true}).pass == Pass::off);
    for (auto extent : {performance,ultra_performance}) {
        exercise(extent,false);
        exercise(extent,true);
    }
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("g++"), "External lab and g++ required")
class ReconstructionTests(unittest.TestCase):
    def test_adapter(self):
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="reconstruct-") as tmp:
            work = Path(tmp)
            (work / "check.cpp").write_text(SOURCE, encoding="ascii", newline="\n")
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            include = Path(__file__).resolve().parents[1] / "integration"
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-I", include,
                            "check.cpp", "-o", "check.exe"], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "check.exe"], cwd=work, env=env, check=True, timeout=10)
