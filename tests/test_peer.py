# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic peer compatibility checks. No sockets or game data."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "peer.hpp"
#include <algorithm>
#include <cassert>
#include <cstddef>
#include <cstdint>

using namespace qr::peer;

constexpr Packet golden{
    'Q','R','L','P', 1,1,3,4, 0x78,0x56,0x34,0xf2, 0,0,0,0,
    8,7,6,5,4,3,2,0x81, 0x18,0x17,0x16,0x15,0x14,0x13,0x12,0x91,
    32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,
    48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63,
    64,65,66,67,68,69,70,71,72,73,74,75,76,77,78,79,
    80,81,82,83,84,85,86,87,88,89,90,91,92,93,94,95,
    96,97,98,99,100,101,102,103,104,105,106,107,108,109,110,111,
    112,113,114,115,116,117,118,119,120,121,122,123,124,125,126,127
};
static_assert(golden.size() == 128);

Message sample(Kind kind) {
    Message m{kind, 0x8102030405060708ULL, 0x9112131415161718ULL,
              {3, 4, 0xf2345678U, {}, {}, {}}};
    for (unsigned i = 0; i < 32; ++i) {
        m.identity.build[i] = 32 + i;
        m.identity.modules[i] = 64 + i;
        m.identity.arena[i] = 96 + i;
    }
    return m;
}

void same(const Message &a, const Message &b) {
    assert(a.kind == b.kind && a.session == b.session && a.generation == b.generation);
    const auto &x = a.identity;
    const auto &y = b.identity;
    assert(x.mode == y.mode && x.rule == y.rule && x.protocol == y.protocol);
    assert(x.build == y.build && x.modules == y.modules && x.arena == y.arena);
}

void valid(const Message &m, const Packet &expected) {
    Packet packet;
    packet.fill(0xff);
    assert(encode(m, packet) == Result::compatible);
    assert(packet == expected);
    Message decoded{};
    assert(decode(expected.data(), expected.size(), decoded) == Result::compatible);
    same(decoded, m);
}

void reject(const std::uint8_t *bytes, std::size_t count, Result reason = Result::malformed) {
    Message decoded = sample(Kind::spectate);
    assert(decode(bytes, count, decoded) == reason);
    same(decoded, Message{});
}

void malformed(const Message &m, const Packet &wire) {
    Packet out = golden;
    assert(encode(m, out) == Result::malformed);
    assert(out == Packet{});
    reject(wire.data(), wire.size());
    assert(compare(m, sample(Kind::join)) == Result::malformed);
    assert(compare(sample(Kind::offer), m) == Result::malformed);
}

void framing() {
    reject(nullptr, golden.size());
    for (std::size_t n = 0; n < golden.size(); ++n)
        reject(golden.data(), n);
    std::array<std::uint8_t, 129> extra{};
    std::copy(golden.begin(), golden.end(), extra.begin());
    reject(extra.data(), extra.size());
    for (int i : {0, 1, 2, 3, 12, 13, 14, 15}) {
        auto wire = golden;
        wire[i] ^= 1;
        reject(wire.data(), wire.size());
    }
    for (int value = 0; value < 256; ++value) {
        auto wire = golden;
        if (value != 1) {
            wire[4] = value;
            reject(wire.data(), wire.size(), Result::version);
        }
        if (value < 1 || value > 3) {
            auto m = sample(Kind::offer);
            wire = golden;
            m.kind = static_cast<Kind>(value);
            wire[5] = value;
            malformed(m, wire);
            m = sample(Kind::join);
            wire = golden;
            wire[5] = 2;
            wire[6] = m.identity.mode = value;
            malformed(m, wire);
        }
        if (value == 2 || value > 4) {
            auto m = sample(Kind::offer);
            wire = golden;
            wire[7] = m.identity.rule = value;
            malformed(m, wire);
        }
    }
}

void required_fields() {
    for (int offset : {8, 16, 24, 32, 64, 96}) {
        auto m = sample(Kind::offer);
        auto wire = golden;
        switch (offset) {
        case 8: m.identity.protocol = 0; break;
        case 16: m.session = 0; break;
        case 24: m.generation = 0; break;
        case 32: m.identity.build = {}; break;
        case 64: m.identity.modules = {}; break;
        case 96: m.identity.arena = {}; break;
        }
        std::fill_n(wire.begin() + offset, offset == 8 ? 4 : offset < 32 ? 8 : 32, 0);
        malformed(m, wire);
    }
    // A single set bit in the last byte is sufficient for each required field.
    Message m{Kind::offer, 1ULL << 63, 1ULL << 63, {1, 0, 1U << 31, {}, {}, {}}};
    m.identity.build.back() = m.identity.modules.back() = m.identity.arena.back() = 0x80;
    Packet wire{'Q','R','L','P',1,1,1,0};
    for (int index : {11, 23, 31, 63, 95, 127})
        wire[index] = 0x80;
    valid(m, wire);
}

void profiles() {
    for (int mode : {1, 2, 3}) {
        for (int rule : {0, 1, 3, 4}) {
            auto offer = sample(Kind::offer);
            auto wire = golden;
            wire[6] = offer.identity.mode = mode;
            wire[7] = offer.identity.rule = rule;
            valid(offer, wire);
            for (int kind : {2, 3}) {
                auto request = offer;
                request.kind = kind == 2 ? Kind::join : Kind::spectate;
                wire[5] = kind;
                valid(request, wire);
                assert(compare(offer, request) == Result::compatible);
                assert(compare(request, offer) == Result::role);
                assert(compare(request, request) == Result::role);
            }
            assert(compare(offer, offer) == Result::role);
        }
    }
}

void precedence(Kind kind) {
    const auto offer = sample(Kind::offer);
    struct Change {
        Result reason;
        void (*apply)(Message &);
    };
    const Change changes[]{
        {Result::malformed, [](Message &m) { m.identity.protocol = 0; }},
        {Result::role, [](Message &m) { m.kind = Kind::offer; }},
        {Result::stale, [](Message &m) { m.session ^= 1ULL << 63; }},
        {Result::stale, [](Message &m) { m.generation ^= 1ULL << 63; }},
        {Result::profile, [](Message &m) { m.identity.mode = 1; }},
        // Clear the high bit without repairing a previous zero protocol.
        {Result::protocol, [](Message &m) { m.identity.protocol &= ~(1U << 31); }},
        {Result::build, [](Message &m) { m.identity.build.back() ^= 1; }},
        {Result::modules, [](Message &m) { m.identity.modules.back() ^= 1; }},
        {Result::arena, [](Message &m) { m.identity.arena.back() ^= 1; }},
        {Result::rules, [](Message &m) { m.identity.rule = 0; }}
    };
    for (const auto &first : changes) {
        auto request = sample(kind);
        first.apply(request);
        assert(compare(offer, request) == first.reason);
        for (const auto &second : changes) {
            if (&second <= &first) continue;
            auto pair = request;
            second.apply(pair);
            assert(compare(offer, pair) == first.reason);
        }
    }
}

void lifecycle(Kind role) {
    Lobby host;
    auto local = sample(role).identity;
    const auto session = sample(Kind::offer).session;
    Packet offer{}, reply = golden;
    assert(host.inspect(reply.data(), reply.size()) == Result::stale);
    assert(host.open(session, local, offer) == Result::compatible);
    assert(offer[24] == 1 && host.inspect(offer.data(), offer.size()) == Result::role);
    assert(respond(offer.data(), offer.size(), Kind::offer, local, reply) == Result::role);
    assert(reply == Packet{});
    assert(respond(offer.data(), offer.size(), role, local, reply) == Result::compatible);
    assert(host.inspect(reply.data(), reply.size()) == Result::compatible);
    assert(host.inspect(reply.data(), reply.size() - 1) == Result::malformed);
    auto stale = reply;
    assert(host.rotate(local.arena, local.rule, offer) == Result::compatible);
    assert(offer[24] == 2 && host.inspect(stale.data(), stale.size()) == Result::stale);
    assert(respond(offer.data(), offer.size(), role, local, reply) == Result::compatible);
    auto arena = local.arena;
    arena.back() ^= 1;
    assert(host.rotate(arena, 1, offer) == Result::compatible);
    assert(host.inspect(reply.data(), reply.size()) == Result::stale);
    assert(respond(offer.data(), offer.size(), role, local, reply) == Result::arena);
    assert(reply == Packet{});
    local.arena = arena;
    assert(respond(offer.data(), offer.size(), role, local, reply) == Result::rules);
    local.rule = 1;
    assert(respond(offer.data(), offer.size(), role, local, reply) == Result::compatible);
    assert(host.inspect(reply.data(), reply.size()) == Result::compatible);
    host.close();
    assert(host.inspect(reply.data(), reply.size()) == Result::stale);
    assert(host.rotate(arena, 1, offer) == Result::malformed && offer == Packet{});
    assert(host.open(session + 1, local, offer) == Result::compatible);
    assert(host.inspect(stale.data(), stale.size()) == Result::stale);
    assert(respond(offer.data(), offer.size(), role, local, reply) == Result::compatible);
    assert(host.rotate({}, 0, offer) == Result::malformed && offer == Packet{});
    assert(host.inspect(reply.data(), reply.size()) == Result::stale);
    assert(host.open(session + 2, local, offer) == Result::compatible);
    assert(respond(offer.data(), offer.size(), role, local, reply) == Result::compatible);
    assert(host.inspect(reply.data(), reply.size()) == Result::compatible);
    assert(host.open(0, local, offer) == Result::malformed && offer == Packet{});
    assert(host.inspect(reply.data(), reply.size()) == Result::stale);
    assert(respond(nullptr, 0, role, local, reply) == Result::malformed && reply == Packet{});
}

int main() {
    lifecycle(Kind::join);
    lifecycle(Kind::spectate);
    profiles();
    framing();
    required_fields();
    precedence(Kind::join);
    precedence(Kind::spectate);
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                     "Needs g++ and an external lab")
class PeerTests(unittest.TestCase):
    def test_wire_and_compatibility(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="peer-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            (work / "fixture.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", include,
                            "fixture.cpp", "-o", "peer.exe"], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "peer.exe"], cwd=work, env=env, check=True, timeout=10)
