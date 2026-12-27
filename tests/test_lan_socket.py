# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic Windows UDP checks using only two loopback endpoints."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "lan_exchange.hpp"
#include <cassert>
#include <chrono>
#include <type_traits>

using qr::lan::allowed;
using qr::lan::Datagram;
using qr::lan::Exchange;
using qr::lan::Socket;

static_assert(!std::is_copy_constructible_v<Socket>);
static_assert(!std::is_copy_assignable_v<Socket>);
static_assert(Datagram{}.size() == 144);
static_assert(Exchange::no_ping != 0);

constexpr auto host_ip = "127.0.0.1";
constexpr auto client_ip = "127.0.0.2";

void addresses() {
    for (auto ip : {host_ip, client_ip, "10.0.0.1", "10.255.255.254",
                    "172.16.0.1", "172.31.255.254", "192.168.0.1", "192.168.255.254"})
        assert(allowed(ip));
    for (auto ip : {"", "*", "localhost", "::1", "::ffff:127.0.0.1", "0.0.0.0",
                    "127.0.0.3", "127.0.1.1", "127.1", "2130706433", "127.0.0.1:1234",
                    "9.255.255.254", "11.0.0.1", "172.15.255.254", "172.32.0.1",
                    "192.167.255.254", "192.169.0.1", "169.254.1.1", "100.64.0.1",
                    "224.0.0.1", "255.255.255.255", "10.1.2.0", "192.168.1.255",
                    "010.1.2.3", "10.01.2.3", "10.1.02.3", "10.1.2.03", "10.1.2.256",
                    "10.256.2.3", "10..2.3", "10.1.2.", "10.1.2.3.", "10.1.2.3.4",
                    " 10.1.2.3", "10.1.2.3\n", "10.1.\t2.3", "10.1.+2.3", "10.1.2.-1",
                    "10.1.2.0x3", "10.1.2.\xef\xbc\x93"})
        assert(!allowed(ip));
    assert(!allowed(std::string("127.0.0.1\0x", 11)));
}

void invalid_requests() {
    for (bool host : {false, true}) {
        Socket s;
        for (unsigned port : {0u, 1u, 1023u, 65536u, 65536u + 1024u, ~0u})
            assert(!s.open(host, host_ip, client_ip, port));
        assert(!s.open(host, host_ip, host_ip, 1024));
        assert(!s.open(host, host_ip, "10.0.0.1", 1024));
        assert(!s.open(host, host_ip, "127.0.0.02", 1024));
        assert(!s.open(host, "127.0.0.01", client_ip, 1024));
        s.close();
        s.close();
    }
    Socket client;
    assert(client.open(false, client_ip, host_ip, 1024));
    assert(client.open(false, client_ip, host_ip, 65535));
}

constexpr unsigned host_addr = 0x7f000001u, client_addr = 0x7f000002u;

// An independent sender lets us vary packet lengths and source endpoints.
// Keep its Winsock reference local so Socket must initialize Winsock itself.
class Sender {
    SOCKET fd;
    sockaddr_in local{};

public:
    explicit Sender(unsigned address) {
        WSADATA version{};
        assert(WSAStartup(MAKEWORD(2, 2), &version) == 0);
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        assert(fd != INVALID_SOCKET);
        const BOOL exclusive = TRUE;
        assert(setsockopt(fd, SOL_SOCKET, SO_EXCLUSIVEADDRUSE,
                          reinterpret_cast<const char *>(&exclusive), sizeof(exclusive)) == 0);
        local.sin_family = AF_INET;
        local.sin_addr.s_addr = htonl(address);
        assert(bind(fd, reinterpret_cast<const sockaddr *>(&local), sizeof(local)) == 0);
        int size = sizeof(local);
        assert(getsockname(fd, reinterpret_cast<sockaddr *>(&local), &size) == 0);
        assert(port() >= 1024);
    }
    Sender(const Sender &) = delete;
    Sender &operator=(const Sender &) = delete;
    ~Sender() {
        assert(closesocket(fd) == 0);
        assert(WSACleanup() == 0);
    }
    unsigned port() const { return ntohs(local.sin_port); }

    void inject(unsigned address, unsigned destination, int count) const {
        std::array<char, 512> bytes{};
        bytes.fill('x');
        assert(count >= 0 && count <= static_cast<int>(bytes.size()));
        sockaddr_in target{};
        target.sin_family = AF_INET;
        target.sin_addr.s_addr = htonl(address);
        target.sin_port = htons(static_cast<u_short>(destination));
        assert(sendto(fd, bytes.data(), count, 0,
                      reinterpret_cast<const sockaddr *>(&target), sizeof(target)) == count);
    }
};

unsigned receive_one(Socket &socket, int expected, const Datagram &payload = {}) {
    using namespace std::chrono;
    const auto deadline = steady_clock::now() + seconds(2);
    for (;;) {
        Datagram data;
        data.fill(0xff);
        unsigned source = 1;
        const int result = socket.receive(data, source);
        if (result != 1)
            assert(data == Datagram{} && source == 0);
        if (result != 0 || expected == 0) {
            assert(result == expected && data == payload);
            return source;
        }
        assert(steady_clock::now() < deadline);
        Sleep(1);
    }
}

unsigned exchange() {
    Socket host, client, duplicate;
    unsigned port = 0;
    for (int attempt = 0; attempt < 4; ++attempt) {
        // Release the ephemeral reservation immediately before the exclusive bind.
        port = Sender(host_addr).port();
        if (host.open(true, host_ip, client_ip, port)) break;
        port = 0;
    }
    assert(port != 0);
    assert(!duplicate.open(true, host_ip, client_ip, port));
    assert(client.open(false, client_ip, host_ip, port));
    receive_one(host, 0);
    receive_one(client, 0);

    Datagram request{}, reply{};
    for (unsigned i = 0; i < request.size(); ++i) {
        request[i] = static_cast<std::uint8_t>(i);
        reply[i] = static_cast<std::uint8_t>(255 - i);
    }
    Sender other_host(host_addr), other_client(client_addr);
    assert(!host.send(reply, other_client.port()));
    assert(!client.send(request, other_host.port()));
    assert(!client.send(request, port + 65536));
    assert(client.send(request, port));
    const auto source = receive_one(host, 1, request);
    assert(source >= 1024 && source <= 65535 && source != other_client.port());

    other_host.inject(host_addr, port, 144);     // Wrong IP for the host.
    receive_one(host, 2);
    other_host.inject(client_addr, source, 144); // Right IP but wrong port for the client.
    receive_one(client, 2);
    for (int size : {0, 143, 145, 512})
        other_client.inject(host_addr, port, size);
    for (int i = 0; i < 4; ++i)
        receive_one(host, 2);
    receive_one(host, 0);

    // Rejected datagrams must not redirect the reply.
    assert(!host.send(reply, other_client.port()));
    assert(host.send(reply, source));
    assert(receive_one(client, 1, reply) == port);
    receive_one(client, 0);

    Datagram replacement;
    replacement.fill('x');
    other_client.inject(host_addr, port, 144);
    assert(receive_one(host, 1, replacement) == other_client.port());
    assert(!host.send(reply, source));
    assert(host.send(reply, other_client.port()));

    assert(!host.open(true, host_ip, host_ip, port));
    receive_one(host, -1);
    assert(!host.send(reply, other_client.port()));
    assert(duplicate.open(true, host_ip, client_ip, port));
    duplicate.close();
    duplicate.close();
    assert(host.open(true, host_ip, client_ip, port));
    assert(!host.send(reply, other_client.port()));
    return port;
}

static void verify_tags() {
    using namespace qr::peer;
    using qr::lan::comparison_tags;
    const Identity local{1, 0, 71, {1}, {1}, {1}};
    Identity scoped, next;
    assert(comparison_tags(local, 256, 513, scoped));
    const Digest expected{TEST_TAG};
    assert(scoped.build == expected && scoped.build != local.build);
    assert(scoped.build != scoped.modules && scoped.modules != scoped.arena);
    assert(comparison_tags(local, 257, 513, next));
    assert(next.build != scoped.build && next.modules != scoped.modules && next.arena != scoped.arena);
    assert(comparison_tags(local, 256, 514, next));
    assert(next.build != scoped.build && next.modules != scoped.modules && next.arena != scoped.arena);
    assert(!comparison_tags(local, 0, 513, next) && !next.mode);
    assert(!comparison_tags(local, 256, 0, next) && !next.mode);
    assert(!comparison_tags({}, 256, 513, next) && !next.mode);

    // Check an actual host offer independently of the client implementation.
    qr::lan::Exchange host;
    Socket probe;
    unsigned port = 0;
    for (int attempt = 0; attempt < 4; ++attempt) {
        port = Sender(host_addr).port();
        if (std::string(host.start(Kind::offer, local, host_ip, client_ip, port, 0)) == "LAN_WAIT") break;
    }
    assert(host.active() && probe.open(false, client_ip, host_ip, port));
    Datagram hello{'Q','R','L','C',1,1,0,0,0,1};
    assert(probe.send(hello, port));
    Sleep(10);
    assert(std::string(host.poll(20)) == "LAN_WAIT");
    receive_one(probe, 0);
    hello[4] = 2;
    assert(probe.send(hello, port));
    Datagram data{};
    unsigned source = 0;
    for (unsigned ms = 30; ms < 2030 && !source; ms += 10) {
        assert(std::string(host.poll(ms)) == "LAN_WAIT");
        Sleep(1);
        const int result = probe.receive(data, source);
        assert(result == 0 || result == 1);
    }
    hello[5] = 2;
    assert(source == port && std::equal(data.begin(), data.begin() + 16, hello.begin()));
    Message offer;
    assert(decode(data.data() + 16, 128, offer) == Result::compatible);
    assert(comparison_tags(local, 256, offer.session, scoped));
    assert(offer.identity.build == scoped.build && offer.identity.modules == scoped.modules &&
           offer.identity.arena == scoped.arena);
    host.close();
    probe.close();

    // Now observe the client against a controlled host. A v1 offer cannot
    // elicit a reply. The v2 reply must use our own tags even on mismatch.
    Socket server;
    assert(server.open(true, host_ip, client_ip, port));
    qr::lan::Exchange client;
    assert(std::string(client.start(Kind::join, local, client_ip, host_ip, port, 0)) == "LAN_WAIT");
    assert(std::string(client.poll(0)) == "LAN_WAIT");
    auto read = [&]() {
        data = {};
        source = 0;
        for (int attempt = 0; attempt < 200 && !source; ++attempt) {
            const int result = server.receive(data, source);
            assert(result == 0 || result == 1);
            if (!source) Sleep(1);
        }
        assert(source != 0);
    };
    read();
    assert(data[4] == 2 && data[5] == 1);
    const auto token = detail::read_le<std::uint64_t>(data.data() + 8);
    assert(comparison_tags(local, token, 513, scoped));
    Identity mismatch = scoped;
    mismatch.arena[0] ^= 1;
    Packet message;
    assert(encode({Kind::offer, 513, 1, mismatch}, message) == Result::compatible);
    std::copy(message.begin(), message.end(), data.begin() + 16);
    data[4] = 1;
    data[5] = 2;
    assert(server.send(data, source));
    Sleep(10);
    assert(std::string(client.poll(50)) == "LAN_WAIT");
    receive_one(server, 0);
    data[4] = 2;
    assert(server.send(data, source));
    for (unsigned ms = 60; ms < 150; ms += 10) {
        Sleep(1);
        assert(std::string(client.poll(ms)) == "LAN_WAIT");
    }
    read();
    assert(data[4] == 2 && data[5] == 3);
    Message reply;
    assert(decode(data.data() + 16, 128, reply) == Result::compatible);
    assert(reply.kind == Kind::join && reply.session == 513 && reply.identity.build == scoped.build &&
           reply.identity.modules == scoped.modules && reply.identity.arena == scoped.arena);
    client.close();
}

static void check_poll(Exchange &side, std::uint64_t now, const char *expected,
                       unsigned sample = Exchange::no_ping) {
    unsigned ms = ~sample;
    assert(std::string(side.poll(now, &ms)) == expected && ms == sample);
}

// Hold each simulated clock still while Windows delivers a loopback datagram.
// The two relay sockets let us delay or repeat a single leg independently.
static Datagram outgoing(Exchange &side, std::uint64_t now, Socket &relay, unsigned phase,
                         unsigned &source) {
    using namespace std::chrono;
    const auto deadline = steady_clock::now() + seconds(2);
    Datagram packet{};
    for (;;) {
        check_poll(side, now, "LAN_WAIT");
        const int result = relay.receive(packet, source);
        assert(result == 0 || result == 1);
        if (result == 1) {
            assert(packet[5] == phase);
            return packet;
        }
        assert(steady_clock::now() < deadline);
        Sleep(1);
    }
}

enum class Timing { normal, zero, retry_offer, lost_request, lost_receipt, rejoin, mismatch, backwards };

static void verify_timing(Timing test) {
    using namespace qr::peer;
    const Identity local{1, 0, 71, {1}, {2}, {3}};
    auto peer = local;
    if (test == Timing::mismatch) ++peer.arena[0];
    Exchange host, client;
    Socket to_host, to_client;
    unsigned port = 0, relay = 0;
    for (int attempt = 0; attempt < 4; ++attempt) {
        port = Sender(host_addr).port();
        if (std::string(host.start(Kind::offer, local, host_ip, client_ip, port, 0)) == "LAN_WAIT") break;
    }
    assert(host.active() && to_host.open(false, client_ip, host_ip, port));
    for (int attempt = 0; attempt < 4; ++attempt) {
        relay = Sender(host_addr).port();
        if (to_client.open(true, host_ip, client_ip, relay)) break;
        relay = 0;
    }
    assert(relay);
    const auto role = test == Timing::normal ? Kind::spectate : Kind::join;
    unsigned source = 0, from_host = 0;
    auto begin = [&](unsigned now) {
        assert(std::string(client.start(role, peer, client_ip, host_ip, relay, now)) == "LAN_WAIT");
        return outgoing(client, now, to_client, 1, source);
    };
    unsigned hello_time = 0;
    auto hello = begin(hello_time);
    unsigned offered = test == Timing::zero ? 0 : 8000;
    auto offer = [&](unsigned now) {
        assert(to_host.send(hello, port));
        return outgoing(host, now, to_host, 2, from_host);
    };
    auto packet = offer(offered);
    if (test == Timing::retry_offer || test == Timing::rejoin) {
        hello_time += 500;
        assert(outgoing(client, hello_time, to_client, 1, source) == hello);
        offered += 500;
        assert(offer(offered) == packet);
        if (test == Timing::rejoin) {
            client.close();
            check_poll(client, hello_time, "LAN_IDLE");
            hello_time += 2000;
            hello = begin(hello_time);
            offered += 2000;
            packet = offer(offered);
        }
    }
    assert(to_client.send(packet, source));
    const unsigned sent = test == Timing::zero ? 0 : hello_time + 170;
    auto request = outgoing(client, sent, to_client, 3, source);
    unsigned received = offered + (test == Timing::zero ? 0 : 37);
    if (test == Timing::lost_request) {
        // Only the retry reaches the host. Its single offer remains timed
        // through the 500 ms delay, and grace begins at first delivery.
        check_poll(host, received, "LAN_WAIT");
        const auto retry = outgoing(client, sent + 500, to_client, 3, source);
        assert(retry == request);
        request = retry;
        received += 500;
    }
    assert(to_host.send(request, port));
    const auto receipt = outgoing(host, received, to_host, 4, from_host);
    if (test == Timing::backwards) {
        check_poll(host, received - 1, "LAN_CLOCK");
        check_poll(client, sent - 1, "LAN_CLOCK");
        assert(!host.active() && !client.active());
        return;
    }
    const bool resent = test == Timing::lost_request || test == Timing::lost_receipt;
    const unsigned elapsed = (test == Timing::zero ? 0 : 23) + (resent ? 500 : 0);
    if (test == Timing::lost_receipt) {
        // Drop the first receipt. The duplicate request must not move the
        // host sample or restart the grace period.
        assert(outgoing(client, sent + 500, to_client, 3, source) == request);
        assert(to_host.send(request, port));
        assert(outgoing(host, received + 500, to_host, 4, from_host) == receipt);
    }
    assert(to_client.send(receipt, source));
    const bool match = test != Timing::mismatch;
    const auto expected = match ? "LAN_MATCH" : "LAN_MAP";
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    for (;;) {
        unsigned ms = 1234;
        const std::string result = client.poll(sent + elapsed, &ms);
        if (result != "LAN_WAIT") {
            assert(result == expected);
            assert(ms == (match && !resent ? elapsed : Exchange::no_ping));
            break;
        }
        assert(ms == Exchange::no_ping && std::chrono::steady_clock::now() < deadline);
        Sleep(1);
    }
    check_poll(host, received + 1599, "LAN_WAIT");
    check_poll(host, received + 1600, expected,
               match && test != Timing::retry_offer ? received - offered : Exchange::no_ping);
    check_poll(host, received + 1600, "LAN_IDLE");
    check_poll(client, sent + elapsed, "LAN_IDLE");
}

static void verify_pair(qr::peer::Identity peer, qr::peer::Kind role, const char *expected) {
    using namespace qr::peer;
    const Identity local{1, 0, 71, {1}, {2}, {3}};
    Exchange host, client;
    unsigned port = 0;
    for (int attempt = 0; attempt < 4; ++attempt) {
        port = Sender(host_addr).port();
        if (std::string(host.start(Kind::offer, local, host_ip, client_ip, port, 0)) == "LAN_WAIT") break;
    }
    assert(host.active());
    assert(std::string(client.start(role, peer, client_ip, host_ip, port, 0)) == "LAN_WAIT");
    // Cancel after the hello. The host must accept a new attempt on this
    // same peer without waiting for the entire 90 second host deadline.
    assert(std::string(client.poll(0)) == "LAN_WAIT");
    Sleep(2);
    assert(std::string(host.poll(20)) == "LAN_WAIT");
    client.close();
    assert(std::string(client.start(role, peer, client_ip, host_ip, port, 25)) == "LAN_WAIT");
    std::string a, b;
    for (unsigned ms = 25; ms <= 7000 && (host.active() || client.active()); ms += 100) {
        if (client.active()) b = client.poll(ms);
        if (host.active()) a = host.poll(ms);
        Sleep(1);
    }
    assert(a == expected && b == expected);
    assert(!host.active() && !client.active());
    assert(std::string(host.poll(4100)) == "LAN_IDLE");
    assert(std::string(client.poll(4100)) == "LAN_IDLE");
    assert(std::string(host.start(Kind::offer, local, host_ip, client_ip, port, 5000)) == "LAN_WAIT");
    check_poll(host, 95000, "LAN_TIMEOUT");
    assert(!host.active());
    assert(std::string(client.start(role, peer, client_ip, host_ip, port, 0)) == "LAN_WAIT");
    check_poll(client, 30000, "LAN_TIMEOUT");
    assert(!client.active());
    client.close();
}

int main() {
    using namespace qr::peer;
    const Identity local{1, 0, 71, {1}, {2}, {3}};
    verify_tags();
    for (auto test : {Timing::normal, Timing::zero, Timing::retry_offer, Timing::lost_request,
                      Timing::lost_receipt, Timing::rejoin, Timing::mismatch, Timing::backwards})
        verify_timing(test);
    verify_pair(local, Kind::join, "LAN_MATCH");
    verify_pair(local, Kind::spectate, "LAN_MATCH");
    auto remote = local;
    remote.build[0]++;
    verify_pair(remote, Kind::join, "LAN_BUILD");
    remote = local;
    remote.mode = 2;
    verify_pair(remote, Kind::join, "LAN_PROFILE");
    remote = local;
    remote.protocol++;
    verify_pair(remote, Kind::join, "LAN_PROTOCOL");
    remote = local;
    remote.rule = 3;
    verify_pair(remote, Kind::join, "LAN_RULES");
    remote = local;
    remote.modules[0]++;
    verify_pair(remote, Kind::spectate, "LAN_GAMEPLAY");
    remote = local;
    remote.arena[0]++;
    verify_pair(remote, Kind::join, "LAN_MAP");
    addresses();
    invalid_requests();
    const auto released = exchange();
    Socket next;
    assert(next.open(true, host_ip, client_ip, released));
    receive_one(next, 0);
}
"""


@unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                     "Needs Windows, g++ and an external lab")
class LanSocketTests(unittest.TestCase):
    def test_endpoints_and_loopback(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="lan-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            preimage = (b"QRLC\x02\x01" + (256).to_bytes(8, "little") + (513).to_bytes(8, "little")
                        + b"\x01" + bytes(31))
            expected = ",".join(map(str, hashlib.sha256(preimage).digest()))
            code = HARNESS.replace("TEST_TAG", expected)
            (work / "fixture.cpp").write_text(code, encoding="ascii", newline="\n")
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static",
                            "-I", include, "fixture.cpp", "-o", "lan.exe", "-lws2_32", "-lbcrypt"],
                           cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "lan.exe"], cwd=work, env=env, check=True, timeout=25)
