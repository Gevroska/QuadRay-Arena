// Independent, internal C++17 fixture contract. Never serialize object layouts.
#pragma once
#include <cstdint>

namespace qr::v1 {
constexpr std::uint32_t version = 1;
enum class Mode : std::uint8_t { classic = 1, free = 2, live = 3 };
enum class Status : std::uint8_t { ok, bad_state, invalid, full, wrong_thread, stale };
enum class Kind : std::uint8_t { key, motion, button, focus };
struct Input {
    std::uint64_t time_us, order;
    Kind kind;
    std::int32_t a, b;
};
struct Command {
    std::uint32_t number;
    std::int32_t server_ms, angles[3], buttons;
    std::uint8_t weapon;
    std::int8_t forward, right, up;
};
struct Pump {
    Status status;
    std::uint32_t count;
    std::uint64_t oldest_age_us;
};
struct Host;
using Sink = void (*)(void *, const Input &) noexcept;
// The caller owns the returned host. All calls are on the creating thread.
// Generation is nonzero and strictly increases per host across restarts.
Host *create() noexcept;
Status start(Host *, Mode, std::uint64_t generation) noexcept;
Status enqueue(Host *, const Input &) noexcept;
Pump pump(Host *, std::uint64_t now_us, std::uint32_t budget, Sink, void *) noexcept;
Status stop(Host *) noexcept;
Status destroy(Host *) noexcept;

// Each probe returns false on any mismatch. No exception may cross the host ABI.
bool host_test() noexcept;
bool replay_test() noexcept;
bool queries_test() noexcept;
} // namespace qr::v1
