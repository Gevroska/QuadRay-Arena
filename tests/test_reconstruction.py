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
#include <fstream>
using namespace qr::dlss;

struct Synthetic final : Provider {
    unsigned calls = 0;
    bool reset = false, fail = false;
    Status support(Pass) noexcept override { return Status::ok; }
    bool optimal(Pass, Quality, Extent, Extent &size) noexcept override { size = input; return true; }
    bool configure(Pass, Quality, Extent) noexcept override { return true; }
    bool query(Pass, Quality, Extent render, Extent, Bounds &bounds) noexcept override {
        bounds = {render, render, render};
        return true;
    }
    bool configure_negotiated(Pass, Quality, Extent, Extent) noexcept override { return true; }
    void retire(Pass) noexcept override {}
    bool evaluate(Pass pass, const Constants &c, const Images &images) noexcept override {
        assert((pass == Pass::rr) == images.noisy_path_radiance);
        assert(c.frame_id == images.frame_id && c.map_generation == images.map_generation);
        assert(c.world_to_view[2] == 1 && c.view_to_clip[11] == 1);
        assert(c.motion_scale_x == 1.f/images.color.extent.width);
        assert(c.motion_scale_y == 1.f/images.color.extent.height);
        reset = c.reset;
        ++calls;
        return !fail;
    }
};
static Images images(std::uint64_t id, Extent output, bool rr, Extent render = input) {
    return {{1,render,Format::rgba16f}, {2,render,rr ? Format::linear_r32f : Format::device_r32f},
            {3,render,Format::rg16f}, {4,render,Format::r8}, {5,{1,1},Format::r32f},
            {6,output,Format::rgba16f}, {7,render,Format::rgba16f}, {8,render,Format::rgba16f},
            {9,render,Format::rgba16f}, {10,render,Format::r32f}, rr, id, 1};
}

static std::vector<std::uint8_t> manifest(Extent output, bool rr, const char *path,
                                          Extent render = input, unsigned frame = 1) {
    const unsigned count = rr ? 10 : 6;
    std::vector<std::uint8_t> packet(40 + 24 * count);
    if (path) {
        std::ifstream stream(path, std::ios::binary);
        stream.read(reinterpret_cast<char *>(packet.data()), packet.size());
        assert(stream && stream.peek() == EOF);
        return packet;
    }
    const auto set = [&](unsigned p, std::uint32_t x) {
        for (auto i = 0u; i < 4; ++i) packet[p+i] = std::uint8_t(x >> (8*i));
    };
    set(0,0x51524901);
    set(4,rr ? 2 : 1);
    set(8,frame);
    set(16,1);
    set(24,render.width);
    set(28,render.height);
    set(32,output.width);
    set(36,output.height);
    auto src = images(frame,output,rr,render);
    src.depth.format = Format::device_r32f;
    Image slots[] = {src.color,src.depth,src.motion,src.validity,src.exposure,src.output,
                     src.diffuse,src.specular,src.normal_roughness,src.specular_distance};
    for (unsigned i = 0; i < count; ++i) {
        unsigned p = 40 + i * 24;
        set(p,unsigned(slots[i].id));
        set(p+4,0x80);
        set(p+8,slots[i].extent.width);
        set(p+12,slots[i].extent.height);
        set(p+16,unsigned(slots[i].format));
    }
    return packet;
}

static void exercise(Extent output, bool rr, const char *path) {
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
    auto packet = manifest(output,rr,path);
    Images check;
    auto decode = [&]() {
        return qr::render::decode_images(packet.data(),packet.size(),plan.pass,output,1,1,check);
    };
    assert(decode() && check.noisy_path_radiance == rr);
    if (!path) assert(check.color.id == (std::uint64_t(0x80) << 32) + 1);
    for (unsigned pos : {0,4,8,12,16,20,24,28,32,36,48,52,56,60,80,84}) {
        packet[pos] ^= 0x80;
        assert(!decode() && !check.color.id && !check.frame_id);
        packet[pos] ^= 0x80;
    }
    assert(!qr::render::decode_images(packet.data(),packet.size()-1,plan.pass,output,1,1,check));
    auto duplicate = packet;
    std::memcpy(duplicate.data()+64,duplicate.data()+40,8);
    assert(!qr::render::decode_images(duplicate.data(),duplicate.size(),plan.pass,output,1,1,check));
    auto first = renderer.resolve_packet(1,packet.data(),packet.size());
    assert(first.upscaled() && first.reconstructed() == rr && provider.reset);
    camera[0] += 1;
    auto second = begin(2);
    assert(second && !second->temporal.reset);
    assert(second->temporal.previous_world_to_clip != second->temporal.world_to_clip);
    assert(renderer.previous_poses().size() == 1 && renderer.previous_poses()[0].vertices[0][3] == 1);
    assert(renderer.resolve(2,images(2,output,rr)).upscaled() && !provider.reset);
    assert(begin(3,true)->temporal.reset);
    assert(renderer.resolve_packet(3,packet.data(),packet.size()).status == Status::resources);
    assert(provider.calls == 2);
    assert(begin(4)->temporal.reset);
    assert(renderer.resolve_packet(5,packet.data(),packet.size()).status == Status::sequence);
    assert(renderer.resolve_packet(4,packet.data(),packet.size()).status == Status::sequence);
    assert(begin(6)->temporal.reset);
    provider.fail = true;
    assert(renderer.resolve(6,images(6,output,rr)).status == Status::evaluation);
    assert(!begin(7) && provider.calls == 3);
}

static void negotiated(bool rr) {
    Synthetic provider;
    qr::render::Reconstruction renderer(&provider);
    const auto pass = rr ? Pass::rr : Pass::sr;
    const Extent hd{1920,1080};
    float camera[] = {7,8,9, 1,0,0, 0,1,0, 0,0,1, 1,0.5f};
    unsigned frame = 0;
    for (Request request : {Request{performance,true,rr,Quality::dlaa,performance},
                            Request{performance,true,rr,Quality::custom,hd},
                            Request{hd,true,rr,Quality::custom,input}}) {
        const auto output = request.output, render = request.render;
        assert(renderer.configure(request).pass == pass);
        auto begin = [&](bool reset) {
            auto p = renderer.begin({++frame,1,1,1,1024,1,false}, camera, sizeof(camera), {});
            assert(p && p->pass == pass && p->temporal.reset == reset);
            const auto &t = p->temporal;
            assert(t.input_width == render.width && t.input_height == render.height);
            assert(t.output_width == output.width && t.output_height == output.height);
        };
        auto accept = [&](bool reset) {
            begin(reset);
            auto packet = manifest(output,rr,nullptr,render,frame);
            Images check;
            assert(!qr::render::decode_images(packet.data(),packet.size(),pass,output,frame,1,check));
            auto wrong = request;
            wrong.output = ultra_performance;
            assert(!qr::render::decode_request_images(packet.data(),packet.size(),pass,wrong,frame,1,check));
            auto result = renderer.resolve_packet(frame,packet.data(),packet.size());
            assert(result.upscaled() && result.reconstructed() == rr && provider.reset == reset);
        };
        accept(true);
        accept(false);
        const auto calls = provider.calls;
        begin(false);
        const auto stale = render == performance ? input : performance;
        auto packet = manifest(output,rr,nullptr,stale,frame);
        assert(renderer.resolve_packet(frame,packet.data(),packet.size()).status == Status::resources);
        begin(true);
        packet = manifest(output,rr,nullptr,render,frame);
        packet[40 + 24 * (rr ? 9 : 2) + 8] ^= 1; // One wrong guide or motion extent.
        assert(renderer.resolve_packet(frame,packet.data(),packet.size()).status == Status::resources);
        begin(true);
        assert(renderer.resolve(frame,images(frame,output,rr,stale)).status == Status::resources);
        assert(provider.calls == calls);
        accept(true);
    }
}

int main(int argc, char **argv) {
    negotiated(false);
    negotiated(true);
    assert(argc == 1 || argc == 5);
    int index = 1;
    qr::render::Reconstruction absent(nullptr);
    assert(absent.configure({performance,true,true}).pass == Pass::off);
    for (auto extent : {performance,ultra_performance}) {
        exercise(extent,false,argc == 5 ? argv[index++] : nullptr);
        exercise(extent,true,argc == 5 ? argv[index++] : nullptr);
    }
}
"""


EXPORT = """extends SceneTree
const Check := preload("res://reconstruction_images_check.gd")

func _initialize() -> void:
    if not Check.self_check():
        quit(2)
        return
    var index := 0
    for target in [Vector2i(2560, 1440), Vector2i(3840, 2160)]:
        for mode in [1, 2]:
            var packet := Check.fixture(mode, target)
            var file := FileAccess.open("res://sample%d.bin" % index, FileAccess.WRITE)
            if packet.is_empty() or file == null:
                quit(1)
                return
            file.store_buffer(packet)
            file.close()
            index += 1
    print("QR_SAMPLE_PACKETS_OK")
    quit()
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("g++"), "External lab and g++ required")
class ReconstructionTests(unittest.TestCase):
    def test_adapter(self):
        self.run_adapter(False)

    @unittest.skipUnless(os.environ.get("QUADRAY_GODOT"), "External Godot required")
    def test_godot_image_manifest(self):
        self.run_adapter(True)

    def run_adapter(self, use_godot):
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="reconstruct-") as tmp:
            work = Path(tmp)
            (work / "check.cpp").write_text(SOURCE, encoding="ascii", newline="\n")
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            include = Path(__file__).resolve().parents[1] / "integration"
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-I", include,
                            "check.cpp", "-o", "check.exe"], cwd=work, env=env, check=True, timeout=90)
            packets = []
            if use_godot:
                (work / "AppData" / "Local").mkdir(parents=True)
                env.update(APPDATA=tmp, LOCALAPPDATA=tmp, USERPROFILE=tmp, HOME=tmp,
                           XDG_DATA_HOME=tmp, XDG_CACHE_HOME=tmp, XDG_CONFIG_HOME=tmp)
                (work / "project.godot").write_text("config_version=5\n", encoding="ascii")
                (work / "export.gd").write_text(EXPORT, encoding="ascii", newline="\n")
                for name in ("path_scene.gd", "motion_pass.gd", "reconstruction_images.gd",
                             "reconstruction_images_check.gd"):
                    shutil.copyfile(include / name, work / name)
                run = subprocess.run([env["QUADRAY_GODOT"], "--headless", "--disable-crash-handler",
                                      "--path", work, "--script", "export.gd", "--log-file", work / "run.log"],
                                     cwd=work, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     timeout=60, check=True)
                self.assertIn(b"QR_SAMPLE_PACKETS_OK", run.stdout)
                self.assertNotIn(b"ERROR:", run.stdout)
                packets = [work / f"sample{i}.bin" for i in range(4)]
            subprocess.run([work / "check.exe", *packets], cwd=work, env=env, check=True, timeout=10)
