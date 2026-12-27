#include "contracts.hpp"

#include <array>
#include <chrono>
#include <cstdio>
#include <new>
#include <thread>

namespace qr::v1 {

struct Host {
    const std::thread::id owner = std::this_thread::get_id();
    bool running = false, dispatching = false;
    std::uint64_t generation = 0;
    std::uint64_t pump_us = 0, last_us = 0, last_order = 0;
    bool has_input = false;
    static constexpr std::uint32_t capacity = 256;
    std::array<Input, capacity> queue{};
    std::uint32_t head = 0, size = 0;
};

namespace {
Status check(const Host *h, bool expect_running) noexcept {
    if (!h) return Status::invalid;
    // Only the immutable owner may be read from a foreign thread.
    if (h->owner != std::this_thread::get_id()) return Status::wrong_thread;
    if (h->dispatching || h->running != expect_running) return Status::bad_state;
    return Status::ok;
}
} // namespace

Host *create() noexcept {
    return new (std::nothrow) Host;
}

Status start(Host *h, Mode mode, std::uint64_t generation) noexcept {
    if (auto s = check(h, false); s != Status::ok) return s;
    if ((mode != Mode::classic && mode != Mode::free) || !generation) return Status::invalid;
    if (generation <= h->generation) return Status::stale;
    h->generation = generation;
    h->pump_us = h->last_us = h->last_order = 0;
    h->has_input = false;
    h->running = true;
    return Status::ok;
}

Status enqueue(Host *h, const Input &event) noexcept {
    if (auto s = check(h, true); s != Status::ok) return s;
    if (event.kind > Kind::focus || event.time_us < h->pump_us ||
        event.time_us < h->last_us || (h->has_input && event.order <= h->last_order))
        return Status::invalid;
    if (h->size == Host::capacity) return Status::full;
    h->queue[(h->head + h->size) % Host::capacity] = event;
    ++h->size;
    h->last_us = event.time_us;
    h->last_order = event.order;
    h->has_input = true;
    return Status::ok;
}

Pump pump(Host *h, std::uint64_t now_us, std::uint32_t budget, Sink sink, void *ctx) noexcept {
    if (auto s = check(h, true); s != Status::ok) return {s, 0, 0};
    if (!sink || !budget || now_us < h->pump_us) return {Status::invalid, 0, 0};
    h->pump_us = now_us;
    h->dispatching = true;
    Pump result{Status::ok, 0, 0};
    while (h->size && result.count < budget) {
        const Input event = h->queue[h->head];
        if (event.time_us > now_us) break;
        if (!result.count) result.oldest_age_us = now_us - event.time_us;
        h->head = (h->head + 1) % Host::capacity;
        --h->size;
        ++result.count;
        sink(ctx, event);
    }
    h->dispatching = false;
    return result;
}

Status stop(Host *h) noexcept {
    if (auto s = check(h, true); s != Status::ok) return s;
    h->head = h->size = 0;
    h->running = false;
    return Status::ok;
}

Status destroy(Host *h) noexcept {
    if (auto s = check(h, false); s != Status::ok) return s;
    delete h;
    return Status::ok;
}

namespace {
using Clock = std::chrono::steady_clock;

bool matches(Pump p, Status status, std::uint32_t count = 0, std::uint64_t age_us = 0) noexcept {
    return p.status == status && p.count == count && p.oldest_age_us == age_us;
}

void discard(void *, const Input &) noexcept {}

bool rejects_calls(Host *h, Status expected) noexcept {
    return start(h, Mode::free, 4) == expected &&
           enqueue(h, {500, 50, Kind::focus, 1, 0}) == expected &&
           matches(pump(h, 500, 1, discard, nullptr), expected) &&
           stop(h) == expected && destroy(h) == expected;
}

struct Capture {
    Host *host;
    Clock::time_point entry{};
    std::array<Input, 3> events{};
    std::uint32_t calls = 0;
    bool rejected = false;
};

void record(void *ctx, const Input &event) noexcept {
    auto &c = *static_cast<Capture *>(ctx);
    if (!c.calls) {
        c.entry = Clock::now();
        c.rejected = rejects_calls(c.host, Status::bad_state);
    }
    if (c.calls < c.events.size()) c.events[c.calls] = event;
    ++c.calls;
}

bool same(const Input &a, const Input &b) noexcept {
    return a.time_us == b.time_us && a.order == b.order &&
           a.kind == b.kind && a.a == b.a && a.b == b.b;
}

bool exercise(Host *h) {
    constexpr Input key{10, 2, Kind::key, 17, 1};
    constexpr Input motion{10, 3, Kind::motion, -14, 23};
    constexpr Input button{30, 5, Kind::button, 2, 0};
    if (!rejects_calls(nullptr, Status::invalid) ||
        enqueue(h, key) != Status::bad_state || stop(h) != Status::bad_state ||
        !matches(pump(h, 0, 1, discard, nullptr), Status::bad_state) ||
        start(h, Mode::live, 2) != Status::invalid ||
        start(h, static_cast<Mode>(255), 2) != Status::invalid ||
        start(h, Mode::classic, 0) != Status::invalid ||
        start(h, Mode::classic, 2) != Status::ok ||
        start(h, Mode::free, 3) != Status::bad_state || destroy(h) != Status::bad_state)
        return false;

    bool blocked = false;
    std::thread other([&] { blocked = rejects_calls(h, Status::wrong_thread); });
    other.join();
    if (!blocked) return false;

    Input source = key;
    if (enqueue(h, source) != Status::ok) return false;
    source = button;
    if (enqueue(h, {10, 3, static_cast<Kind>(255), 0, 0}) != Status::invalid ||
        enqueue(h, {9, 3, Kind::motion, 1, 1}) != Status::invalid ||
        enqueue(h, key) != Status::invalid ||
        enqueue(h, {11, 1, Kind::focus, 1, 0}) != Status::invalid ||
        enqueue(h, motion) != Status::ok || enqueue(h, source) != Status::ok)
        return false;

    Capture capture{h};
    if (!matches(pump(h, 100, 1, nullptr, nullptr), Status::invalid) ||
        !matches(pump(h, 100, 0, record, &capture), Status::invalid) ||
        !matches(pump(h, 9, 2, record, &capture), Status::ok) || capture.calls)
        return false;
    // Wall time measures dispatch to first callback entry only. The session clock is synthetic.
    const auto before = Clock::now();
    const auto first = pump(h, 25, 1, record, &capture);
    const auto elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(capture.entry - before);
    if (!matches(first, Status::ok, 1, 15) || capture.calls != 1 || !capture.rejected ||
        elapsed.count() < 0 || !same(capture.events[0], key) ||
        !matches(pump(h, 24, 1, record, &capture), Status::invalid) ||
        !matches(pump(h, 25, 2, record, &capture), Status::ok, 1, 15) ||
        !matches(pump(h, 40, 2, record, &capture), Status::ok, 1, 10) ||
        capture.calls != 3 || !same(capture.events[1], motion) || !same(capture.events[2], button) ||
        enqueue(h, {39, 6, Kind::focus, 0, 0}) != Status::invalid ||
        enqueue(h, {40, 5, Kind::focus, 0, 0}) != Status::invalid ||
        enqueue(h, {40, 6, Kind::focus, 0, 0}) != Status::ok)
        return false;

    if (stop(h) != Status::ok || stop(h) != Status::bad_state ||
        start(h, Mode::free, 1) != Status::stale || start(h, Mode::free, 2) != Status::stale ||
        start(h, Mode::free, 3) != Status::ok ||
        !matches(pump(h, 0, 1, discard, nullptr), Status::ok))
        return false;
    for (std::uint32_t i = 0; i < Host::capacity; ++i) {
        if (enqueue(h, {i, i, Kind::focus, 1, 0}) != Status::ok) return false;
    }
    constexpr Input overflow{Host::capacity, Host::capacity, Kind::focus, 0, 0};
    if (enqueue(h, overflow) != Status::full ||
        !matches(pump(h, 0, 1, discard, nullptr), Status::ok, 1) ||
        enqueue(h, overflow) != Status::ok)
        return false;

    std::uint64_t next = 1;
    auto ordered = [](void *ctx, const Input &event) noexcept {
        auto &i = *static_cast<std::uint64_t *>(ctx);
        if (same(event, {i, i, Kind::focus, i == Host::capacity ? 0 : 1, 0})) ++i;
    };
    if (!matches(pump(h, UINT64_MAX, UINT32_MAX, ordered, &next), Status::ok,
                 Host::capacity, UINT64_MAX - 1) || next != Host::capacity + 1 ||
        !matches(pump(h, UINT64_MAX, 1, discard, nullptr), Status::ok) ||
        stop(h) != Status::ok)
        return false;
    std::printf("QR_HOST queue_age_us=%llu dispatch_ns=%lld\n",
                static_cast<unsigned long long>(first.oldest_age_us),
                static_cast<long long>(elapsed.count()));
    return true;
}
} // namespace

bool host_test() noexcept {
    Host *h = create();
    if (!h) return false;
    bool passed = false;
    try {
        passed = exercise(h);
    } catch (...) {
        // A failed thread launch fails the probe and still retires its session.
    }
    if (h->running) stop(h);
    return destroy(h) == Status::ok && passed;
}
} // namespace qr::v1
