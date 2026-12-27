#include "contracts.hpp"

#include <array>
#include <cstdio>
#include <cstring>

namespace qr::v1 {
namespace {
constexpr std::uint32_t commands = 10'000;
constexpr std::uint32_t pairs = 5;
constexpr std::int64_t bias = 1LL << 31;

// Prefix sums of a repeating 1, 8, 16, 66, 67 ms command stream.
constexpr std::uint64_t ingress_us(std::uint32_t i) noexcept {
    constexpr int offset_ms[] = {1, 9, 25, 91, 158};
    return (158ULL * (i / 5) + offset_ms[i % 5]) * 1000 + 37;
}

Command source(std::uint32_t i) noexcept {
    const auto n = static_cast<std::int32_t>(i);
    const auto ms = static_cast<std::int32_t>(ingress_us(i) / 1000);
    const auto axis = [](int v) { return static_cast<std::int8_t>(v % 256 - 128); };
    return {0x7ffff000u + i, ms - 120'000,
            {INT32_MIN + n, INT32_MAX - n, 3600 - 17 * n}, -1 - 257 * n,
            static_cast<std::uint8_t>(i % 256), axis(n), axis(3 * n + 1), axis(5 * n + 2)};
}

// Fixture only. Use motion pairs as opaque signed words, never as gameplay input.
// Bias the unsigned number into signed range without narrowing out of range.
Status send(Host *host, std::uint32_t i, const Command &c) noexcept {
    const std::int32_t words[][2] = {
        {static_cast<std::int32_t>(c.number - bias), c.server_ms},
        {c.angles[0], c.angles[1]}, {c.angles[2], c.buttons},
        {c.weapon, c.forward}, {c.right, c.up}
    };
    for (std::uint32_t p = 0; p < pairs; ++p) {
        const auto status = enqueue(host, {ingress_us(i), i * pairs + p + 1, Kind::motion,
                                           words[p][0], words[p][1]});
        if (status != Status::ok) return status;
    }
    return Status::ok;
}

struct Reader {
    std::array<Input, pairs> packet{};
    std::uint32_t received{};
    const char *failure{};
    std::int64_t expected{}, actual{};

    void check(const char *field, std::int64_t want, std::int64_t got) noexcept {
        if (!failure && want != got) {
            failure = field;
            expected = want;
            actual = got;
        }
    }

    void accept(const Input &event) noexcept {
        if (failure) return;
        const auto i = received / pairs;
        const auto p = received % pairs;
        check("order", received + 1, event.order);
        check("time_us", ingress_us(i), event.time_us);
        check("kind", static_cast<int>(Kind::motion), static_cast<int>(event.kind));
        if (failure) return;
        packet[p] = event;
        if (p + 1 == pairs) {
            // Compare before narrowing so a corrupted byte cannot wrap back to a match.
            const auto c = source(i);
            check("number", c.number, packet[0].a + bias);
            check("server_ms", c.server_ms, packet[0].b);
            check("angles[0]", c.angles[0], packet[1].a);
            check("angles[1]", c.angles[1], packet[1].b);
            check("angles[2]", c.angles[2], packet[2].a);
            check("buttons", c.buttons, packet[2].b);
            check("weapon", c.weapon, packet[3].a);
            check("forward", c.forward, packet[3].b);
            check("right", c.right, packet[4].a);
            check("up", c.up, packet[4].b);
        }
        if (!failure) ++received;
    }
};

void receive(void *context, const Input &event) noexcept {
    static_cast<Reader *>(context)->accept(event);
}

enum class Fault { none, change, drop };
constexpr std::uint32_t fault_index = 7;

Reader run(Host *host, std::uint32_t hz, Fault fault) noexcept {
    Reader reader;
    std::uint32_t next = 0;
    for (std::uint64_t frame = 1; next < commands && !reader.failure; ++frame) {
        // Zero Hz means event-driven dispatch. Skip one presentation interval
        // of 128 ms on each capped schedule to exercise catch-up.
        const auto now = hz ? frame * 1'000'000 / hz + (frame >= 100 ? 128'000 : 0)
                            : ingress_us(next);
        const auto first = next;
        while (next < commands && ingress_us(next) <= now) {
            const auto i = next++;
            if (i == fault_index && fault == Fault::drop) continue;
            auto c = source(i);
            if (i == fault_index && fault == Fault::change) ++c.right;
            const auto status = send(host, i, c);
            reader.check("enqueue", 0, static_cast<int>(status));
            if (reader.failure) return reader;
        }
        const auto result = pump(host, now, 64, receive, &reader);
        reader.check("pump", 0, static_cast<int>(result.status));
        reader.check("delivered_pairs", next * pairs, reader.received);
        reader.check("pump_count", (next - first) * pairs, result.count);
        reader.check("oldest_age_us", next == first ? 0 : now - ingress_us(first),
                     result.oldest_age_us);
    }
    return reader;
}

bool trial(Host *host, Mode mode, std::uint32_t hz, std::uint64_t generation, Fault fault) noexcept {
    if (start(host, mode, generation) != Status::ok) return false;
    const auto result = run(host, hz, fault);
    if (stop(host) != Status::ok) return false;
    if (fault != Fault::none) {
        const char *field = fault == Fault::change ? "right" : "delivered_pairs";
        return result.failure && result.received / pairs == fault_index &&
               std::strcmp(result.failure, field) == 0;
    }
    if (!result.failure) return result.received == commands * pairs;
    std::fprintf(stderr, "Replay mode=%u hz=%u run=%llu index=%u field=%s expected=%lld actual=%lld\n",
                 static_cast<unsigned>(mode), hz, static_cast<unsigned long long>(generation),
                 result.received / pairs, result.failure, static_cast<long long>(result.expected),
                 static_cast<long long>(result.actual));
    return false;
}
} // namespace

bool replay_test() noexcept {
    Host *host = create();
    if (!host) return false;
    bool ok = trial(host, Mode::free, 0, 1, Fault::change) &&
              trial(host, Mode::free, 0, 2, Fault::drop);
    std::uint64_t generation = 2;
    // Both passes must match the independent source at every command boundary.
    for (auto mode : {Mode::classic, Mode::free}) {
        for (auto hz : {60u, 85u, 125u, 0u}) {
            for (int pass = 0; pass < 2 && ok; ++pass)
                ok = trial(host, mode, hz, ++generation, Fault::none);
        }
    }
    return destroy(host) == Status::ok && ok;
}
} // namespace qr::v1
