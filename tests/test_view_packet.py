# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic camera conversion at the native scene boundary."""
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
int main() {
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
    def test_projection_and_inverse(self):
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="view-") as tmp:
            work = Path(tmp)
            (work / "check.cpp").write_text(SOURCE, encoding="ascii", newline="\n")
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            include = Path(__file__).resolve().parents[1] / "integration"
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-I", include,
                            "check.cpp", "-o", "check.exe"], cwd=work, env=env, check=True, timeout=60)
            subprocess.run([work / "check.exe"], cwd=work, env=env, check=True, timeout=10)
