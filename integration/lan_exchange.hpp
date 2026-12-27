// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "lan_socket.hpp"
#include "peer.hpp"
#include <algorithm>
#include <bcrypt.h>

namespace qr::lan {
// Bind each comparison to both participants' fresh random values. These
// public tags reduce linkability. They cannot hide a known catalog from
// observers or authenticate a peer. Never fall back to stable digests.
inline bool comparison_tags(const peer::Identity &local, std::uint64_t token,
                            std::uint64_t session, peer::Identity &out) noexcept {
    out = {};
    if (!token || !peer::detail::valid({peer::Kind::offer, session, 1, local})) return false;
    BCRYPT_ALG_HANDLE algorithm = nullptr;
    if (BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_SHA256_ALGORITHM, nullptr, 0) < 0) return false;
    const auto tag = [&](std::uint8_t field, const peer::Digest &value, peer::Digest &result) {
        std::array<std::uint8_t, 54> input{'Q','R','L','C',2,field};
        peer::detail::write_le(input.data() + 6, token);
        peer::detail::write_le(input.data() + 14, session);
        std::copy(value.begin(), value.end(), input.begin() + 22);
        BCRYPT_HASH_HANDLE hash = nullptr;
        if (BCryptCreateHash(algorithm, &hash, nullptr, 0, nullptr, 0, 0) < 0) return false;
        const bool ok = BCryptHashData(hash, input.data(), input.size(), 0) >= 0 &&
                        BCryptFinishHash(hash, result.data(), result.size(), 0) >= 0;
        BCryptDestroyHash(hash);
        return ok && result != peer::Digest{};
    };
    peer::Identity scoped{local.mode, local.rule, local.protocol, {}, {}, {}};
    const bool success = tag(1, local.build, scoped.build) && tag(2, local.modules, scoped.modules) &&
                         tag(3, local.arena, scoped.arena);
    BCryptCloseAlgorithmProvider(algorithm, 0);
    if (success) out = scoped;
    return success;
}

// Direct compatibility v2. A fixed endpoint and fresh correlation numbers
// prevent cross-talk between checks. They do not authenticate either peer.
// The desktop owner pumps a bounded number of packets per tick. No game,
// credential, archive, remote path or executable is accepted by this layer.
class Exchange {
    using Kind = peer::Kind;
    using Result = peer::Result;
    using Packet = peer::Packet;
    enum Phase : unsigned char { hello = 1, offer, request, receipt };

    Socket socket_;
    peer::Lobby lobby_;
    peer::Identity local_{};
    Packet offer_{}, request_{};
    Kind role_{};
    unsigned port_ = 0, client_ = 0;
    std::uint64_t token_ = 0, session_ = 0, start_ = 0, retry_ = 0, completed_ = 0;
    unsigned transmissions_ = 0, measured_sends_ = 0;
    std::uint64_t last_poll_ = 0, sent_at_ = 0;
    bool accepted_ = false, answered_ = false, sent_request_ = false;
    Result comparison_ = Result::malformed;

    static const char *status(Result result) noexcept {
        switch (result) {
            case Result::compatible: return "LAN_MATCH";
            case Result::profile: return "LAN_PROFILE";
            case Result::protocol: return "LAN_PROTOCOL";
            case Result::build: return "LAN_BUILD";
            case Result::modules: return "LAN_GAMEPLAY";
            case Result::arena: return "LAN_MAP";
            case Result::rules: return "LAN_RULES";
            default: return "LAN_INVALID";
        }
    }

    static Datagram envelope(Phase phase, std::uint64_t token, const Packet &body) noexcept {
        Datagram packet{'Q','R','L','C',2,phase,0,0};
        peer::detail::write_le(packet.data() + 8, token);
        std::copy(body.begin(), body.end(), packet.begin() + 16);
        return packet;
    }

    const char *finish(const char *code) noexcept {
        close();
        return code;
    }

    // A repeated offer or request has no sequence number to distinguish its
    // replies. Suppress the ambiguous sample without changing delivery.
    const char *complete(std::uint64_t received, unsigned *rtt_ms) noexcept {
        if (rtt_ms && comparison_ == Result::compatible && measured_sends_ == 1 &&
            received >= sent_at_ && received - sent_at_ < no_ping)
            *rtt_ms = static_cast<unsigned>(received - sent_at_);
        return finish(status(comparison_));
    }

    bool transmit(Phase phase, const Packet &data, unsigned port) noexcept {
        if (++transmissions_ > 96 || !socket_.send(envelope(phase, token_, data), port)) return false;
        if (phase == offer || phase == request) {
            ++measured_sends_;
            sent_at_ = last_poll_;
        }
        return true;
    }

public:
    // The host deadline is 90 seconds. Zero is a valid same-tick sample.
    static constexpr unsigned no_ping = 90000;
    bool active() const noexcept { return port_ != 0; }

    void close() noexcept {
        socket_.close();
        lobby_.close();
        local_ = {};
        offer_ = request_ = {};
        role_ = {};
        port_ = client_ = transmissions_ = measured_sends_ = 0;
        last_poll_ = sent_at_ = 0;
        token_ = session_ = start_ = retry_ = completed_ = 0;
        comparison_ = Result::malformed;
        accepted_ = answered_ = sent_request_ = false;
    }

    // now is monotonic wall time in milliseconds, independent of engine time.
    // Retain a copy only for the check. Open after explicit selection and
    // fresh local verification, never from a discovery or received packet.
    const char *start(Kind role, const peer::Identity &local, const std::string &address,
                      const std::string &remote, unsigned port, std::uint64_t now) noexcept {
        close();
        std::uint64_t random = 0;
        if (BCryptGenRandom(nullptr, reinterpret_cast<PUCHAR>(&random), sizeof(random),
                            BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0 || !random)
            return "LAN_RANDOM";
        if (!peer::detail::valid({role, random, 1, local})) return "LAN_INVALID";
        if (!socket_.open(role == Kind::offer, address, remote, port)) return "LAN_SOCKET";
        role_ = role;
        port_ = port;
        local_ = local;
        last_poll_ = start_ = retry_ = now;
        if (role == Kind::offer) session_ = random;
        else token_ = random;
        return "LAN_WAIT";
    }

    // The optional output belongs to the caller for this poll only. Report
    // an application round trip on the final compatible reply, never a peer
    // timestamp, file check duration or the host's receipt grace period.
    const char *poll(std::uint64_t now, unsigned *rtt_ms = nullptr) noexcept {
        if (rtt_ms) *rtt_ms = no_ping;
        if (!active()) return "LAN_IDLE";
        if (now < last_poll_) return finish("LAN_CLOCK");
        last_poll_ = now;
        const bool host = role_ == Kind::offer;
        if (answered_ && now - completed_ >= 1600) return complete(completed_, rtt_ms);
        if (!answered_ && now - start_ >= (host ? 90000u : 30000u)) return finish("LAN_TIMEOUT");
        for (unsigned budget = 0; budget < 8; ++budget) {
            Datagram packet{};
            unsigned source = 0;
            const int got = socket_.receive(packet, source);
            if (!got) break;
            if (got < 0) return finish("LAN_SOCKET");
            if (got != 1 || std::memcmp(packet.data(), "QRLC", 4) || packet[4] != 2 ||
                packet[6] || packet[7]) continue;
            const auto token = peer::detail::read_le<std::uint64_t>(packet.data() + 8);
            if (!token) continue;
            Packet data{};
            std::copy(packet.begin() + 16, packet.end(), data.begin());
            if ((token_ && token != token_) || (client_ && source != client_)) {
                // A cancelled client restarts with a fresh token and port.
                // After two quiet seconds allow another hello, retaining the
                // original deadline and transmission budget. Retire the old offer.
                if (!host || answered_ || packet[5] != hello || data != Packet{} ||
                    now < retry_ + 1750) continue;
                std::uint64_t next = 0;
                if (BCryptGenRandom(nullptr, reinterpret_cast<PUCHAR>(&next), sizeof(next),
                                    BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0 || !next) return finish("LAN_RANDOM");
                session_ = next;
                lobby_.close();
                token_ = client_ = measured_sends_ = 0;
                sent_at_ = 0;
            }
            if (host) {
                if (packet[5] == hello && data == Packet{} && !answered_) {
                    if (token_ && now < retry_) continue;
                    if (!token_) {
                        peer::Identity scoped;
                        if (!comparison_tags(local_, token, session_, scoped) ||
                            lobby_.open(session_, scoped, offer_) != Result::compatible)
                            return finish("LAN_INVALID");
                    }
                    token_ = token;
                    client_ = source;
                    retry_ = now + 250;
                    if (!transmit(offer, offer_, source)) return finish("LAN_SOCKET");
                } else if (packet[5] == request && client_ && (!answered_ || data == request_)) {
                    const auto result = lobby_.inspect(data.data(), data.size());
                    if (result == Result::malformed || result == Result::role ||
                        result == Result::version || result == Result::stale) continue;
                    if (answered_ && now < retry_) continue;
                    if (!answered_) {
                        request_ = data;
                        comparison_ = result;
                        completed_ = now;
                        answered_ = true;
                    }
                    retry_ = now + 250;
                    if (!transmit(receipt, offer_, source)) return finish("LAN_SOCKET");
                }
            } else if (packet[5] == offer && !accepted_) {
                peer::Message received;
                if (peer::decode(data.data(), data.size(), received) != Result::compatible ||
                    received.kind != Kind::offer || received.generation != 1) continue;
                // Send session tags even on mismatch so the host can
                // independently report the same diagnostic.
                peer::Identity scoped;
                if (!comparison_tags(local_, token_, received.session, scoped)) return finish("LAN_INVALID");
                peer::Message reply{role_, received.session, received.generation, scoped};
                if (peer::encode(reply, request_) != Result::compatible) return finish("LAN_INVALID");
                comparison_ = peer::compare(received, reply);
                offer_ = data;
                accepted_ = true;
                retry_ = now;
            } else if (packet[5] == receipt && sent_request_ && data == offer_) {
                return complete(now, rtt_ms);
            }
        }
        if (!host && now >= retry_) {
            if (!transmit(accepted_ ? request : hello, request_, port_)) return finish("LAN_SOCKET");
            sent_request_ = accepted_;
            retry_ = now + 500;
        }
        return "LAN_WAIT";
    }
};
} // namespace qr::lan
