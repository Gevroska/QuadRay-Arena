# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic camera, actor and raster packets at the native scene boundary."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


SOURCE = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "view_packet.hpp"
#include <cassert>
#include <limits>
using namespace qr::view;
using Vec = std::array<float, 4>;

static Vec mul(const Matrix &m, Vec v) {
    Vec result{};
    for (int i = 0; i < 16; ++i) result[i%4] += v[i/4]*m[i];
    return result;
}
static void check(Vec a, Vec b) {
    // Allow one relative float epsilon at large homogeneous clip distances.
    for (int i = 0; i < 4; ++i)
        assert(std::abs(a[i]-b[i]) < 0.00001f + std::abs(b[i])*std::numeric_limits<float>::epsilon());
}
static void put(std::uint8_t *p, std::uint32_t bits) {
    for (int i = 0; i < 4; ++i) p[i] = std::uint8_t(bits >> (8*i));
}
static void check_actor_indices() {
    constexpr std::size_t bytes = 240;
    alignas(4) std::array<std::uint8_t, bytes+2> packet{};
    for (std::size_t i = 0; i < packet.size(); ++i) packet[i] = std::uint8_t(37*i+9);
    auto *data = packet.data()+1;
    std::array<std::int32_t, 8193> slots{};
    slots[0] = 8191;
    slots[8191] = 23;
    for (int p : {20, 60, 100}) {
        put(data+p, 0);
        put(data+120+p, 8191);
    }
    const auto original = packet;
    auto expected = original;
    for (int p : {20, 60, 100}) {
        put(expected.data()+1+p, 16383);
        put(expected.data()+1+120+p, 8215);
    }
    assert(actor_indices(data, 120, 1));
    assert(actor_indices(data, bytes, 8192) && packet == original);
    assert(rebase_actors(data, bytes, slots.data(), 8192, 8192) && packet == expected);
    packet = original;
    // A single local material can refer to the last persistent slot.
    expected = original;
    for (int p : {20, 60, 100}) put(expected.data()+1+p, 8191);
    assert(rebase_actors(data, 120, slots.data(), 1, 0) && packet == expected);
    packet = original;
    assert(!actor_indices(nullptr, bytes, 8192));
    assert(!rebase_actors(nullptr, bytes, slots.data(), 8192, 0));
    assert(!rebase_actors(data, bytes, nullptr, 8192, 0) && packet == original);
    auto reject = [&](std::size_t length, std::size_t count) {
        const auto before = packet;
        assert(!actor_indices(data, length, count));
        assert(!rebase_actors(data, length, slots.data(), count, 5));
        assert(packet == before);
    };
    reject(0, 8192);
    reject(bytes-1, 8192);
    reject(120*1048577, 8192);
    reject(120, 0);
    reject(bytes, 8193);
    reject(bytes, 8191);
    // Even an unused mapping must be valid before changing the first triangle.
    for (int invalid : {-1, 8192}) {
        slots[8190] = invalid;
        assert(!rebase_actors(data, bytes, slots.data(), 8192, 0) && packet == original);
    }
    slots[8190] = 0;
    assert(!rebase_actors(data, bytes, slots.data(), 8192, 8193) && packet == original);
    for (int p : {20, 60, 100}) {
        put(data+120+p, 0);
        reject(bytes, 8192);
        packet = original;
    }
    for (int p : {20, 60, 100}) put(data+120+p, 0xffffffffu);
    reject(bytes, 8192);
}
static void check_previous_pose() {
    constexpr std::size_t bytes = 240, capacity = 96;
    alignas(4) std::array<std::uint8_t, bytes+4> a{}, b{};
    alignas(4) std::array<std::uint8_t, capacity+4> output{};
    for (int offset : {0, 1}) {
        auto *old = a.data()+offset;
        auto *now = b.data()+offset;
        auto *out = output.data()+offset;
        output.fill(0xa5);
        const auto untouched = output;
        auto expected = output;
        for (int i = 0; i < 6; ++i) {
            for (int k = 0; k < 40; ++k) {
                old[40*i+k] = std::uint8_t(71*i+k);
                now[40*i+k] = old[40*i+k] ^ (k < 12 || k >= 28 ? 0xff : 0);
            }
            std::memcpy(expected.data()+offset+16*i, old+40*i, 12);
            put(expected.data()+offset+16*i+12, 0x3f800000u);
        }
        put(old+212, 0);
        put(now+212, 0);
        assert(previous_pose(old, now, bytes, out, capacity) && output == expected);
        output = untouched;
        assert(previous_pose(old, now, 120, out, capacity));
        std::memset(expected.data()+offset+48, 0xa5, 48);
        assert(output == expected);
        output = untouched;
        auto reject = [&](std::size_t length, std::size_t room) {
            assert(!previous_pose(old, now, length, out, room) && output == untouched);
        };
        assert(!previous_pose(nullptr, now, bytes, out, capacity));
        assert(!previous_pose(old, nullptr, bytes, out, capacity));
        assert(!previous_pose(old, now, bytes, nullptr, capacity) && output == untouched);
        reject(0, capacity);
        reject(200, capacity); // Complete vertices but a partial triangle.
        reject(bytes-1, capacity);
        reject(120*1048577, 48*1048577);
        reject(bytes, capacity-1);
        // The last vertex can veto the whole range, including a signed-zero UV.
        for (int k = 212; k < 228; ++k) {
            now[k] ^= 0x80;
            reject(bytes, capacity);
            now[k] ^= 0x80;
        }
    }
}
static void check_actors() {
    // Three triangles, only the first and last emissive. Unaligned packet base.
    constexpr std::size_t bytes = 360;
    std::array<std::uint8_t, bytes+1> packet{};
    auto *data = packet.data()+1;
    const std::uint8_t kinds[] = {0, 1, 2, 3};
    for (int i = 0; i < 9; ++i) {
        put(data+40*i+20, i/3 != 1);
        put(data+40*i+24, 0xffffffffu); // Packed color has no float constraints.
    }
    const auto original = packet;
    std::int32_t ids[] = {-1,-1,-1};
    std::size_t used = 42;
    assert(actor_mesh(data, bytes, kinds, 4, 17, ids, 2, used));
    assert(used == 2 && ids[0] == 17 && ids[1] == 19 && ids[2] == -1 && packet == original);
    assert(actor_mesh(data, 120, kinds, 4, INT32_MAX, ids, 1, used));
    assert(used == 1 && ids[0] == INT32_MAX);
    assert(actor_mesh(nullptr, 0, kinds, 4, 0, nullptr, 0, used) && used == 0);
    assert(actor_mesh(data+120, 120, kinds, 4, 0, nullptr, 0, used) && used == 0);
    assert(!actor_mesh(data, bytes, kinds, 4, 0, nullptr, 0, used));
    assert(!actor_mesh(data, bytes, kinds, 4, 0, nullptr, 2, used));
    assert(!actor_mesh(nullptr, bytes, kinds, 4, 0, ids, 2, used));
    assert(!actor_mesh(data, bytes, nullptr, 4, 0, ids, 2, used));
    assert(!actor_mesh(data, bytes, kinds, 0, 0, ids, 2, used));
    auto reject = [&](std::size_t length, std::int32_t offset, std::size_t capacity) {
        ids[0] = ids[1] = -1;
        used = 42;
        assert(!actor_mesh(data, length, kinds, 4, offset, ids, capacity, used));
        assert(used == 0 && ids[0] == -1 && ids[1] == -1 && ids[2] == -1);
    };
    reject(bytes-1, 0, 2);
    reject(bytes, -1, 2);
    reject(bytes, INT32_MAX-1, 2);
    reject(bytes, 0, 1);
    for (auto material : {2u, 3u, 4u, 0xffffffffu}) {
        for (int i = 6; i < 9; ++i) put(data+40*i+20, material);
        reject(bytes, 0, 2);
    }
    packet = original;
    put(data+320+20, 0);
    reject(bytes, 0, 2); // Valid index, inconsistent within the last triangle.
    packet = original;
    for (int i = 6; i < 9; ++i) {
        for (int field : {0,4,8,12,16,28,32,36}) {
            const auto limit = field < 12 ? 0x48000000u : field < 20 ? 0x49800000u : 0x3f8147aeu;
            auto *p = data+40*i+field;
            for (auto sign : {0u, 0x80000000u}) {
                put(p, sign | limit);
                assert(actor_mesh(data, bytes, kinds, 4, 0, ids, 2, used) && used == 2);
                for (auto invalid : {limit+1, 0x7f800000u, 0x7f800001u, 0x7fc00000u}) {
                    put(p, sign | invalid);
                    reject(bytes, 0, 2);
                }
            }
            put(p, 0);
        }
    }
    assert(packet == original);
}
static void check_positions() {
    constexpr std::size_t a = 64, b = 128, end = 192;
    std::uint8_t packet[end+1]{};
    auto *data = packet+1;
    for (int i = 0; i < 2; ++i)
        std::memset(data+b+32*i+12, 0xff, 20);
    assert(same_positions(data, end, a, b, 2));
    assert(same_positions(data, end, b, b, 2));
    for (int byte = 0; byte < 12; ++byte) {
        data[b+32+byte] = 1;
        assert(!same_positions(data, end, a, b, 2));
        assert(same_positions(data, end, a, b, 1));
        data[b+32+byte] = 0;
    }
    put(data+b, 0x80000000u); // Negative and positive zero have different bits.
    assert(!same_positions(data, end, a, b, 2));
    put(data+a, 0x80000000u);
    assert(same_positions(data, end, a, b, 2));
    assert(!same_positions(nullptr, end, a, b, 2));
    assert(!same_positions(data, end, a, b, 0));
    assert(!same_positions(data, end, a, b, 3));
    assert(!same_positions(data, end, b, a, 3));
    assert(!same_positions(data, end-1, a, b, 2));
    assert(!same_positions(data, end, 32, 32, 1));
    assert(!same_positions(data, end, a+1, a+1, 1));
    assert(!same_positions(data, end, end, end, 1));
    assert(!same_positions(data, end, SIZE_MAX-31, b, 1));
    assert(!same_positions(data, end, a, SIZE_MAX-31, 1));
    assert(!same_positions(data, end, a, b, SIZE_MAX/32+1));
}
int main() {
    check_actor_indices();
    check_previous_pose();
    check_actors();
    check_positions();
    float data[] = {7,8,9, 1,0,0, 0,1,0, 0,0,1, 1,0.5f};
    unsigned char unaligned[sizeof(data)+1];
    std::memcpy(unaligned+1, data, sizeof(data));
    Packet p;
    assert(decode(unaligned+1, sizeof(data), 2, 1024, p));
    check(mul(p.world_to_clip, {9,8,9,1}), {0,0,0,2});
    check(mul(p.world_to_clip, {1031,8,9,1}), {0,0,1024,1024});
    check(mul(p.world_to_clip, {9,10,10,1}), {-2,-2,0,2});
    check(mul(p.world_to_clip, {9,6,8,1}), {2,2,0,2});
    for (int i = 0; i < 32; ++i) {
        const float angle = i*0.19f;
        data[3] = data[7] = std::cos(angle);
        data[4] = std::sin(angle);
        data[6] = -data[4];
        assert(decode(data, sizeof(data), 0.25f, 65536, p));
        const Vec point = {1,13,-2,1};
        const auto v = mul(p.world_to_view, point);
        check(mul(p.view_to_world, v), point);
        const auto clip = mul(p.view_to_clip, v);
        check(mul(p.clip_to_view, clip), v);
        check(mul(p.world_to_clip, point), clip);
    }
    assert(!decode(data, sizeof(data)-1, 1, 2, p));
    check(mul(p.world_to_clip, {1,2,3,1}), {});
    assert(!decode(nullptr, sizeof(data), 1, 2, p));
    assert(!decode(data, sizeof(data), 2, 2, p));
    assert(!decode(data, sizeof(data), 0, 1, p));
    data[11] = -1;
    assert(!decode(data, sizeof(data), 1, 2, p));
    data[11] = 1;
    data[13] = 0;
    assert(!decode(data, sizeof(data), 1, 2, p));
    data[13] = 1;
    data[0] = std::numeric_limits<float>::quiet_NaN();
    assert(!decode(data, sizeof(data), 1, 2, p));
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("g++"), "External lab and g++ required")
class ViewPacketTests(unittest.TestCase):
    def test_projection_inverse_and_mesh_packets(self):
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="view-") as tmp:
            work = Path(tmp)
            (work / "check.cpp").write_text(SOURCE, encoding="ascii", newline="\n")
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            include = Path(__file__).resolve().parents[1] / "integration"
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-I", include,
                            "check.cpp", "-o", "check.exe"], cwd=work, env=env, check=True, timeout=60)
            subprocess.run([work / "check.exe"], cwd=work, env=env, check=True, timeout=10)
