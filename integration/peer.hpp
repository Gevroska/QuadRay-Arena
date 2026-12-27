// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace qr::peer {
using Digest = std::array<std::uint8_t, 32>;
using Packet = std::array<std::uint8_t, 128>;

enum class Kind : std::uint8_t { offer = 1, join = 2, spectate = 3 };

struct Identity {
    std::uint8_t mode{}, rule{};
    std::uint32_t protocol{};
    Digest build{}, modules{}, arena{};
};

struct Message {
    Kind kind{};
    std::uint64_t session{}, generation{};
    Identity identity{};
};

enum class Result {
    compatible, malformed, version, role, stale, profile, protocol, build, modules, arena, rules
};

namespace detail {
inline bool valid(const Message &message) noexcept {
    const auto &id = message.identity;
    return (message.kind == Kind::offer || message.kind == Kind::join || message.kind == Kind::spectate) &&
           message.session && message.generation && id.protocol && id.mode >= 1 && id.mode <= 3 &&
           (id.rule == 0 || id.rule == 1 || id.rule == 3 || id.rule == 4) &&
           id.build != Digest{} && id.modules != Digest{} && id.arena != Digest{};
}

template<typename UInt>
inline void write_le(std::uint8_t *bytes, UInt value) noexcept {
    for (std::size_t i = 0; i < sizeof(UInt); ++i)
        bytes[i] = static_cast<std::uint8_t>(value >> (8 * i));
}

template<typename UInt>
inline UInt read_le(const std::uint8_t *bytes) noexcept {
    UInt value = 0;
    for (std::size_t i = 0; i < sizeof(UInt); ++i)
        value |= static_cast<UInt>(bytes[i]) << (8 * i);
    return value;
}
} // namespace detail

// QRLP v1 checks compatibility only. It does not authenticate peers.
// Any thread may use independent outputs. Inputs are borrowed for the call.
// Both conversions clear the caller's output on failure.
inline Result encode(const Message &message, Packet &out) noexcept {
    out = {};
    if (!detail::valid(message)) return Result::malformed;
    const auto &id = message.identity;
    std::memcpy(out.data(), "QRLP", 4);
    out[4] = 1;
    out[5] = static_cast<std::uint8_t>(message.kind);
    out[6] = id.mode;
    out[7] = id.rule;
    detail::write_le(out.data() + 8, id.protocol);
    // Bytes 12 through 15 remain zero.
    detail::write_le(out.data() + 16, message.session);
    detail::write_le(out.data() + 24, message.generation);
    std::memcpy(out.data() + 32, id.build.data(), id.build.size());
    std::memcpy(out.data() + 64, id.modules.data(), id.modules.size());
    std::memcpy(out.data() + 96, id.arena.data(), id.arena.size());
    return Result::compatible;
}

inline Result decode(const std::uint8_t *bytes, std::size_t length, Message &out) noexcept {
    out = {};
    if (!bytes || length != Packet{}.size() || std::memcmp(bytes, "QRLP", 4) != 0)
        return Result::malformed;
    if (bytes[4] != 1) return Result::version;
    if (bytes[12] || bytes[13] || bytes[14] || bytes[15]) return Result::malformed;

    Message message;
    auto &id = message.identity;
    message.kind = static_cast<Kind>(bytes[5]);
    id.mode = bytes[6];
    id.rule = bytes[7];
    id.protocol = detail::read_le<std::uint32_t>(bytes + 8);
    message.session = detail::read_le<std::uint64_t>(bytes + 16);
    message.generation = detail::read_le<std::uint64_t>(bytes + 24);
    std::memcpy(id.build.data(), bytes + 32, id.build.size());
    std::memcpy(id.modules.data(), bytes + 64, id.modules.size());
    std::memcpy(id.arena.data(), bytes + 96, id.arena.size());
    if (!detail::valid(message)) return Result::malformed;
    out = message;
    return Result::compatible;
}

inline Result compare(const Message &offer, const Message &request) noexcept {
    if (!detail::valid(offer) || !detail::valid(request)) return Result::malformed;
    if (offer.kind != Kind::offer || request.kind == Kind::offer) return Result::role;
    if (offer.session != request.session || offer.generation != request.generation) return Result::stale;
    const auto &a = offer.identity;
    const auto &b = request.identity;
    if (a.mode != b.mode) return Result::profile;
    if (a.protocol != b.protocol) return Result::protocol;
    if (a.build != b.build) return Result::build;
    if (a.modules != b.modules) return Result::modules;
    if (a.arena != b.arena) return Result::arena;
    if (a.rule != b.rule) return Result::rules;
    return Result::compatible;
}

// Single lobby owner. Copy identities at the point of verification.
// Compatibility never allocates a slot, launches a VM or authorizes a join.
class Lobby {
    Message offer_{};

public:
    Lobby() = default;
    Lobby(const Lobby &) = delete;
    Lobby &operator=(const Lobby &) = delete;

    void close() noexcept { offer_ = {}; }

    // The host supplies a fresh nonzero session identifier on every open.
    // Failed opens and rotations cannot leave the old map available.
    Result open(std::uint64_t session, const Identity &identity, Packet &wire) noexcept {
        close();
        Message next{Kind::offer, session, 1, identity};
        const auto result = encode(next, wire);
        if (result == Result::compatible) offer_ = next;
        return result;
    }

    Result rotate(const Digest &arena, std::uint8_t rule, Packet &wire) noexcept {
        auto next = offer_;
        close();
        ++next.generation;
        next.identity.arena = arena;
        next.identity.rule = rule;
        const auto result = encode(next, wire);
        if (result == Result::compatible) offer_ = next;
        return result;
    }

    // Call again against the current map after any asynchronous checks.
    Result inspect(const std::uint8_t *bytes, std::size_t length) const noexcept {
        if (!offer_.session) return Result::stale;
        Message request;
        const auto result = decode(bytes, length, request);
        return result == Result::compatible ? compare(offer_, request) : result;
    }
};

// A reply is always derived from the client's locally verified content.
// Never echo a remote identity as proof of the client's installation.
inline Result respond(const std::uint8_t *bytes, std::size_t length, Kind role,
                      const Identity &local, Packet &wire) noexcept {
    Message offer;
    auto result = decode(bytes, length, offer);
    wire = {};
    if (result != Result::compatible) return result;
    Message request{role, offer.session, offer.generation, local};
    result = compare(offer, request);
    return result == Result::compatible ? encode(request, wire) : result;
}
} // namespace qr::peer
