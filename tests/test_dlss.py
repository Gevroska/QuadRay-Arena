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
    Extent input{t.input_width, t.input_height};
    Extent out{t.output_width, t.output_height};
    return {{1, input, Format::rgba16f}, {2, input, Format::d32f}, {3, input, Format::rg16f},
            {4, input, Format::r8}, {5, {1, 1}, Format::r32f}, {6, out, Format::rgba16f},
            {7, input, Format::rgba16f}, {8, input, Format::rgba16f}, {9, input, Format::rgba16f},
            {10, input, Format::r32f}, noisy, t.frame_id, t.map_generation};
}

struct Mock : Provider {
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

struct Negotiated final : Mock {
    Request expected{};
    Bounds sr{}, rr{};
    Pass rejected = Pass::off;
    bool allow_resize = false;
    bool resize_sr(Quality q, Extent render, Extent out) noexcept override {
        assert(active == Pass::sr && q == expected.quality && out == expected.output);
        assert(detail::contains(sr, render));
        calls += 'd';
        return allow_resize;
    }

    void expect(Request request) {
        expected = request;
        target = request.output;
        sr = rr = {request.render, request.render, request.render};
    }
    bool query(Pass p, Quality q, Extent render, Extent out, Bounds &sizes) noexcept override {
        assert(active == Pass::off && (p == Pass::sr || (p == Pass::rr && expected.rr)));
        assert(q == expected.quality && render == expected.render && out == expected.output);
        calls += 'q';
        sizes = p == Pass::sr ? sr : rr;
        return p != rejected;
    }
    bool configure_negotiated(Pass p, Quality q, Extent render, Extent out) noexcept override {
        assert(active == Pass::off && (p == Pass::sr || (p == Pass::rr && expected.rr)));
        assert(q == expected.quality && render == expected.render && out == expected.output);
        active = p;
        calls += p == Pass::sr ? 'S' : 'R';
        return setup_ok;
    }
};

static void profiles() {
    for (bool rr : {false, true}) {
        Negotiated m;
        Session s(&m);
        Temporal t;
        for (auto request : {
                Request{performance, true, rr, Quality::dlaa, performance},
                Request{performance, true, rr, Quality::custom, performance},
                Request{performance, true, rr, Quality::custom, {1920, 1080}},
                Request{performance, true, rr, Quality::performance, input},
                Request{performance, true, rr, Quality::ultra_performance, {853, 480}},
                Request{performance, true, rr, Quality::ultra_performance, {854, 480}},
                Request{performance, true, rr, Quality::custom, {870, 490}},
                Request{performance, true, rr, Quality::custom, {871, 490}},
                Request{ultra_performance, true, rr, Quality::ultra_performance, input},
                Request{{1920, 1080}, true, rr, Quality::quality, input},
                Request{{1920, 1080}, true, rr, Quality::balanced, {1114, 626}},
                Request{{1920, 1080}, true, rr, Quality::ultra_quality, {1478, 832}},
                Request{{960, 540}, true, rr, Quality::custom, {320, 180}}}) {
            m.calls.clear();
            m.expect(request);
            const auto plan = s.configure(request);
            assert(plan.pass == (rr ? Pass::rr : Pass::sr));
            const std::string retire = t.frame_id == 1 ? "" : "x";
            assert(m.calls == retire + (rr ? "sqrqR" : "sqS"));
            const auto extent = request.input_extent();
            t.input_width = extent.width;
            t.input_height = extent.height;
            t.output_width = request.output.width;
            t.output_height = request.output.height;
            assert(s.evaluate(t, View{}, scene(t, rr)).evaluated == plan.pass && m.last.reset);
            assert(m.last.motion_scale_x == 1.f / extent.width && m.last.motion_scale_y == 1.f / extent.height);
            ++t.frame_id;
            assert(s.evaluate(t, View{}, scene(t, rr)).evaluated == plan.pass && !m.last.reset);
            ++t.frame_id;
        }
    }
}

static void limits() {
    for (unsigned units = 60; units <= 240; ++units) {
        const Extent out{16 * units, 9 * units};
        for (unsigned percent = 34; percent <= 100; ++percent) {
            const Extent render{(out.width * percent + 50) / 100, (out.height * percent + 50) / 100};
            assert(detail::validate({out, true, true, Quality::custom, render}) == Status::ok);
        }
    }
    static_assert(detail::valid_extents({427, 240}, input));
    static_assert(!detail::valid_extents({426, 240}, input));
    static_assert(detail::valid_extents({1532, 861}, performance));
    static_assert(!detail::valid_extents({1525, 857}, performance));
    const Request want{performance, true, true, Quality::custom, {1920, 1080}};
    Mock legacy;
    assert(Session(&legacy).configure(want).pass == Pass::off && legacy.calls == "sr");
    Negotiated m;
    Session s(&m);
    for (Request bad : {
            Request{{1920, 1080}, true, true},
            Request{performance, true, true, Quality::legacy, input},
            Request{performance, true, true, Quality::custom},
            Request{performance, true, true, Quality::dlaa, input},
            Request{performance, true, true, Quality::quality, performance},
            Request{performance, true, true, static_cast<Quality>(99), input},
            Request{{944, 531}, true, true, Quality::custom, {640, 360}},
            Request{{3856, 2169}, true, true, Quality::custom, input},
            Request{{1920, 1081}, true, true, Quality::custom, input},
            Request{performance, true, true, Quality::custom, {852, 480}},
            Request{performance, true, true, Quality::custom, {1920, 1079}},
            Request{performance, true, true, Quality::custom, {2561, 1441}},
            Request{performance, true, true, Quality::custom, {0xffffffffu, 0xffffffffu}}}) {
        assert(s.configure(bad).pass == Pass::off && m.calls.empty());
    }
    m.expect(want);
    m.rr = m.sr = {};
    assert(s.configure(want).sr == Status::settings);
    m.rr = m.sr = {input, performance, want.render};
    assert(s.configure(want).rr == Status::settings);
    m.rr = m.sr = {input, input, {1920, 1079}};
    assert(s.configure(want).sr == Status::resolution);
    m.rr = m.sr = {{1921, 1080}, performance, performance};
    assert(s.configure(want).rr == Status::resolution && m.active == Pass::off);
    m.rr = m.sr = {input, input, performance};
    m.rejected = Pass::rr;
    auto plan = s.configure(want);
    assert(plan.pass == Pass::sr && plan.rr == Status::settings);
    Temporal t;
    t.input_width = want.render.width;
    t.input_height = want.render.height;
    assert(s.evaluate(t, View{}, scene(t, true)).status == Status::resources);
    ++t.frame_id;
    assert(s.evaluate(t, View{}, scene(t)).evaluated == Pass::sr);
    m.rejected = Pass::off;
    m.deny = Pass::sr;
    plan = s.configure(want);
    assert(plan.pass == Pass::rr && plan.sr == Status::unsupported);
    ++t.frame_id;
    assert(s.evaluate(t, View{}, scene(t, true)).reconstructed() && m.last.reset);
    m.deny = Pass::off;
    m.setup_ok = false;
    m.calls.clear();
    assert(s.configure(want).rr == Status::setup && m.calls == "xsqrqRx" && m.active == Pass::off);
    m.setup_ok = true;
    m.evaluation_ok = false;
    m.calls.clear();
    assert(s.configure(want).pass == Pass::rr);
    ++t.frame_id;
    assert(s.evaluate(t, View{}, scene(t, true)).status == Status::evaluation && m.calls == "sqrqRex");
    ++t.frame_id;
    assert(s.evaluate(t, View{}, scene(t)).status == Status::evaluation && m.calls == "sqrqRex");
    m.evaluation_ok = true;
    assert(s.configure(want).pass == Pass::rr);
    assert(s.evaluate(t, View{}, scene(t, true)).reconstructed() && m.last.reset);
}

static void stale() {
    for (bool rr : {false, true}) {
        Negotiated m;
        Session s(&m);
        Temporal t;
        m.expect({performance, true, rr, Quality::performance, input});
        assert(s.configure(m.expected).pass != Pass::off);
        assert(s.evaluate(t, View{}, scene(t, rr)).upscaled());
        m.expect({performance, true, rr, Quality::custom, {1920, 1080}});
        assert(s.configure(m.expected).pass != Pass::off);
        const auto calls = m.calls;
        assert(s.evaluate(t, View{}, scene(t, rr)).status == Status::sequence);
        ++t.frame_id;
        assert(s.evaluate(t, View{}, scene(t, rr)).status == Status::temporal);
        ++t.frame_id;
        auto stale_images = scene(t, rr);
        t.input_width = 1920;
        t.input_height = 1080;
        assert(s.evaluate(t, View{}, stale_images).status == Status::resources);
        ++t.frame_id;
        auto bad = scene(t, rr);
        (rr ? bad.specular_distance : bad.motion).extent = input;
        assert(s.evaluate(t, View{}, bad).status == Status::resources);
        ++t.frame_id;
        assert(s.evaluate(t, View{}, scene(t, !rr)).status == Status::resources && m.calls == calls);
        ++t.frame_id;
        assert(s.evaluate(t, View{}, scene(t, rr)).upscaled() && m.last.reset);
    }
}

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

static void resize_between_frames() {
    Negotiated provider;
    Session s(&provider);
    Temporal t;
    constexpr Extent large{1920,1080};
    const Request sr{performance,true,false,Quality::performance,input};
    provider.expect(sr);
    provider.sr = {input, input, performance};
    assert(!s.resize_sr(large));
    assert(s.configure(sr).pass == Pass::sr);
    auto step = [&]() { return s.evaluate(t, View{}, scene(t)); };
    assert(step().upscaled() && provider.last.reset);
    assert(!s.resize_sr({1264,711}) && !s.resize_sr({1920,1079}));
    assert(!s.resize_sr(performance) && s.resize_sr(input));
    assert(provider.calls == "sqSe");
    assert(!s.resize_sr(large));
    ++t.frame_id;
    assert(step().upscaled() && !provider.last.reset);
    provider.allow_resize = true;
    assert(s.resize_sr(large));
    assert(step().status == Status::sequence);
    t.input_width = large.width;
    t.input_height = large.height;
    ++t.frame_id;
    assert(step().upscaled() && provider.last.reset);
    assert(provider.last.motion_scale_x == 1.f / large.width && provider.last.motion_scale_y == 1.f / large.height);
    assert(s.resize_sr(large));
    ++t.frame_id;
    assert(step().upscaled() && !provider.last.reset);
    assert(s.resize_sr(input));
    ++t.frame_id;
    assert(step().status == Status::temporal);
    t.input_width = input.width;
    t.input_height = input.height;
    ++t.frame_id;
    assert(step().upscaled() && provider.last.reset);
    assert(provider.calls == "sqSededeede");
    auto rr = sr;
    rr.rr = true;
    provider.expect(rr);
    provider.sr = provider.rr = {input, input, performance};
    assert(s.configure(rr).pass == Pass::rr && !s.resize_sr(large));
    provider.rejected = Pass::rr;
    assert(s.configure(rr).pass == Pass::sr && !s.resize_sr(large));
    provider.expect({performance,true,false,Quality::dlaa,performance});
    provider.sr = {input, input, performance};
    assert(s.configure(provider.expected).pass == Pass::sr && !s.resize_sr(large));
    provider.expect(sr);
    assert(s.configure(sr).pass == Pass::sr && !s.resize_sr(large));
    assert(s.configure({}).pass == Pass::off && !s.resize_sr(input));
}

int main() {
    resize_between_frames();
    profiles();
    limits();
    stale();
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
