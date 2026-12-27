# SPDX-License-Identifier: GPL-2.0-or-later
"""CPU-only rejection, routing and lifetime tests for synthetic reconstruction."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "dlss.hpp"
#include <cassert>
#include <limits>
#include <string>

using namespace qr::dlss;
constexpr Matrix identity{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
constexpr float nan_value = std::numeric_limits<float>::quiet_NaN();

struct Temporal {
    std::uint64_t frame_id = 1, map_generation = 1, history_epoch = 1;
    std::uint32_t input_width = 1280, input_height = 720, output_width = 2560, output_height = 1440;
    bool reset = false;
    float jitter_x_px = -.25f, jitter_y_px = .125f, exposure = 2;
    Matrix world_to_clip = identity, previous_world_to_clip = identity;
};

struct View {
    Matrix world_to_view = identity, view_to_world = identity, view_to_clip = identity, clip_to_view = identity;
};

static Images scene(const Temporal &t, bool noisy = false) {
    Extent out{t.output_width, t.output_height};
    return {{1, input, Format::rgba16f}, {2, input, Format::d32f}, {3, input, Format::rg16f},
            {4, input, Format::r8}, {5, {1, 1}, Format::r32f}, {6, out, Format::rgba16f},
            {7, input, Format::rgba16f}, {8, input, Format::rgba16f}, {9, input, Format::rgba16f},
            {10, input, Format::r32f}, noisy, t.frame_id, t.map_generation};
}

struct Mock final : Provider {
    std::string calls;
    Pass deny = Pass::off, bad_settings = Pass::off, mismatch = Pass::off;
    bool setup_ok = true, evaluation_ok = true;
    Constants last{};
    Pass active = Pass::off;
    Extent target = performance;
    void check(Quality q, Extent out) const {
        assert(out == target);
        assert(q == (out == performance ? Quality::performance : Quality::ultra_performance));
    }
    Status support(Pass p) noexcept override {
        calls += p == Pass::sr ? 's' : 'r';
        return deny == p ? Status::unsupported : Status::ok;
    }
    bool optimal(Pass p, Quality q, Extent out, Extent &size) noexcept override {
        check(q, out);
        calls += 'o';
        size = mismatch == p ? Extent{1280, 719} : input;
        return bad_settings != p;
    }
    bool configure(Pass p, Quality q, Extent out) noexcept override {
        check(q, out);
        assert(active == Pass::off);
        active = p;
        calls += p == Pass::sr ? 'S' : 'R';
        return setup_ok;
    }
    bool evaluate(Pass p, const Constants &c, const Images &images) noexcept override {
        assert(active == p && images.output.extent == target);
        assert(images.noisy_path_radiance == (p == Pass::rr));
        calls += 'e';
        last = c;
        return evaluation_ok;
    }
    void retire(Pass p) noexcept override {
        assert(active == p);
        active = Pass::off;
        calls += 'x';
    }
};

static void routing() {
    for (Extent target : {performance, ultra_performance}) {
        for (bool rr : {false, true}) {
            Mock m;
            m.target = target;
            {
                Session s(&m);
                auto plan = s.configure({target, true, rr});
                assert(plan.pass == (rr ? Pass::rr : Pass::sr));
                assert(plan.sr == Status::ok && plan.rr == (rr ? Status::ok : Status::disabled));
                Temporal t;
                t.output_width = target.width;
                t.output_height = target.height;
                t.previous_world_to_clip[0] = 4;
                auto images = scene(t, rr);
                if (rr) images.depth.format = Format::linear_r32f;
                else images.normal_roughness = {};
                auto result = s.evaluate(t, View{}, images);
                assert(result.status == Status::ok && result.evaluated == plan.pass);
                assert(result.upscaled() && result.reconstructed() == rr);
                assert(m.last.reset && m.last.previous_world_to_clip == identity);
                assert(m.last.jitter_x_px == -.25f && m.last.jitter_y_px == .125f && m.last.exposure == 2);
                assert(m.last.motion_scale_x == 1.f / 1280 && m.last.motion_scale_y == 1.f / 720);
                ++t.frame_id;
                images.frame_id = t.frame_id;
                assert(s.evaluate(t, View{}, images).upscaled());
                assert(!m.last.reset && m.last.previous_world_to_clip[0] == 4);
            }
            assert(m.calls == (rr ? "soroReex" : "soSeex"));
        }
    }
}

static void negotiation() {
    const Request want{performance, true, true};
    assert(Session(nullptr).configure(want).sr == Status::unavailable);
    Mock m;
    Session s(&m);
    assert(s.configure({performance, false, true}).pass == Pass::off);
    assert(s.configure({{2560, 1441}, true, true}).sr == Status::target);
    assert(m.calls.empty());
    m.deny = Pass::sr;
    assert(s.configure(want).sr == Status::unsupported && m.calls == "s");
    m.deny = Pass::off;
    m.bad_settings = Pass::sr;
    assert(s.configure(want).sr == Status::settings);
    m.bad_settings = Pass::off;
    m.mismatch = Pass::sr;
    assert(s.configure(want).sr == Status::resolution);
    m.mismatch = Pass::rr;
    auto plan = s.configure(want);
    assert(plan.pass == Pass::sr && plan.rr == Status::resolution);
    m.mismatch = Pass::off;
    m.bad_settings = Pass::rr;
    assert(s.configure(want).rr == Status::settings);
    m.bad_settings = Pass::off;
    m.deny = Pass::rr;
    plan = s.configure(want);
    assert(plan.pass == Pass::sr && plan.rr == Status::unsupported);
    Temporal t;
    assert(s.evaluate(t, View{}, scene(t, true)).status == Status::resources);
    ++t.frame_id;
    assert(s.evaluate(t, View{}, scene(t)).evaluated == Pass::sr);
    assert(s.configure({}).pass == Pass::off && m.active == Pass::off);
    assert(s.evaluate(t, View{}, scene(t)).status == Status::disabled);
}

static void errors() {
    for (bool rr : {false, true}) {
        Request want{performance, true, rr};
        Mock m;
        Session s(&m);
        m.setup_ok = false;
        assert(s.configure(want).sr == Status::setup && m.active == Pass::off);
        m.setup_ok = true;
        m.evaluation_ok = false;
        assert(s.configure(want).sr == Status::ok);
        Temporal t;
        const auto result = s.evaluate(t, View{}, scene(t, rr));
        assert(result.status == Status::evaluation && !result.upscaled() && !result.reconstructed());
        assert(m.active == Pass::off);
        const auto calls = m.calls;
        ++t.frame_id;
        assert(s.evaluate(t, View{}, scene(t, rr)).status == Status::evaluation && m.calls == calls);
        m.evaluation_ok = true;
        assert(s.configure(want).sr == Status::ok);
        assert(s.evaluate(t, View{}, scene(t, rr)).upscaled() && m.last.reset);
    }
}

static void validation() {
    Mock m;
    Session s(&m);
    assert(s.configure({performance, true, true}).pass == Pass::rr);
    Temporal t;
    View v;
    Images i = scene(t, true);
    for (Image *slot : {&i.color, &i.depth, &i.motion, &i.validity, &i.exposure,
                        &i.output, &i.diffuse, &i.specular, &i.normal_roughness, &i.specular_distance}) {
        auto saved = *slot;
        for (Image bad : {Image{}, Image{saved.id, saved.extent, Format::invalid},
                          Image{saved.id, {1, 2}, saved.format},
                          Image{saved.id == 1 ? 6u : 1u, saved.extent, saved.format}}) {
            i.frame_id = t.frame_id;
            *slot = bad;
            assert(s.evaluate(t, v, i).status == Status::resources);
            ++t.frame_id;
        }
        *slot = saved;
    }
    assert(s.evaluate(t, v, i).status == Status::resources);
    i.frame_id = ++t.frame_id;
    i.map_generation = 2;
    assert(s.evaluate(t, v, i).status == Status::resources);
    i.frame_id = ++t.frame_id;
    i.map_generation = t.map_generation;
    i.noisy_path_radiance = false;
    assert(s.evaluate(t, v, i).status == Status::resources);
    i.noisy_path_radiance = true;
    auto reject = [&](Temporal invalid, View camera) {
        invalid.frame_id = ++t.frame_id;
        assert(s.evaluate(invalid, camera, i).status == Status::temporal);
    };
    auto bad = t;
    bad.input_width = 1279; reject(bad, v);
    bad = t; bad.output_height = 2160; reject(bad, v);
    bad = t; bad.jitter_x_px = nan_value; reject(bad, v);
    bad = t; bad.jitter_y_px = 2; reject(bad, v);
    bad = t; bad.exposure = 0; reject(bad, v);
    bad = t; bad.exposure = nan_value; reject(bad, v);
    bad = t; bad.world_to_clip = {}; reject(bad, v);
    v.view_to_world[1] = nan_value; reject(t, v);
    assert(m.calls == "soroR");
    assert(s.configure({performance, true, false}).pass == Pass::sr);
    i = scene(t);
    i.depth.format = Format::linear_r32f;
    i.frame_id = ++t.frame_id;
    assert(s.evaluate(t, View{}, i).status == Status::resources);
    i.frame_id = ++t.frame_id;
    i.depth.format = Format::device_r32f;
    assert(s.evaluate(t, View{}, i).upscaled());
}

static void lifecycle() {
    Mock m;
    Session s(&m);
    Temporal t;
    assert(s.configure({performance, true, false}).pass == Pass::sr);
    auto step = [&]() { return s.evaluate(t, View{}, scene(t)); };
    for (auto *counter : {&t.frame_id, &t.map_generation, &t.history_epoch}) {
        *counter = 0;
        assert(step().status == Status::sequence);
        *counter = std::uint64_t{1} << 63;
        assert(step().status == Status::sequence);
        *counter = 1;
    }
    assert(step().upscaled() && m.last.reset);
    assert(step().status == Status::sequence);
    ++t.frame_id;
    assert(step().upscaled() && !m.last.reset);
    ++t.frame_id;
    t.previous_world_to_clip[0] = nan_value;
    assert(step().status == Status::temporal);
    ++t.frame_id;
    assert(step().upscaled() && m.last.reset);
    t.previous_world_to_clip = identity;
    t.frame_id += 2;
    assert(step().upscaled() && m.last.reset);
    ++t.frame_id;
    ++t.map_generation;
    assert(step().upscaled() && m.last.reset);
    ++t.frame_id;
    ++t.history_epoch;
    assert(step().upscaled() && m.last.reset && m.last.history_epoch == 2);
    ++t.frame_id;
    --t.history_epoch;
    assert(step().status == Status::sequence);
    ++t.map_generation;
    assert(step().upscaled() && m.last.reset && m.last.history_epoch == 1);
    ++t.frame_id;
    --t.map_generation;
    assert(step().status == Status::sequence);
    ++t.map_generation;
    t.reset = true;
    assert(step().upscaled() && m.last.reset);
    t.reset = false;
    assert(s.configure({performance, true, true}).pass == Pass::rr);
    assert(step().status == Status::sequence);
    ++t.frame_id;
    assert(s.evaluate(t, View{}, scene(t, true)).reconstructed() && m.last.reset);
}

int main() {
    routing();
    negotiation();
    errors();
    validation();
    lifecycle();
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                     "Needs g++ and an external lab")
class ReconstructionTests(unittest.TestCase):
    def test_synthetic_provider(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="dlss-") as directory:
            work = Path(directory)
            (work / "mock.cpp").write_text(HARNESS, encoding="utf-8", newline="\n")
            env = dict(os.environ, TEMP=directory, TMP=directory, TMPDIR=directory)
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", include,
                            "mock.cpp", "-o", "mock.exe"], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "mock.exe"], cwd=work, env=env, check=True, timeout=10)
