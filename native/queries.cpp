#include "contracts.hpp"

#include <array>
#include <chrono>
#include <cstdio>
#include <thread>

namespace qr::v1 {
namespace {
struct Point {
    float x, y, z;
};

bool operator==(Point a, Point b) {
    return a.x == b.x && a.y == b.y && a.z == b.z;
}

Point mix(Point a, Point b, float t) {
    return {a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t};
}

Point display(Point p) { return {-p.y, p.z, -p.x}; }
Point source(Point p) { return {-p.z, -p.x, p.y}; }
Point turn(Point p) { return {-p.y, p.x, p.z}; }

bool basis_test() {
    // Conjugate a positive quarter turn about source up into display space.
    const auto rotate = [](Point p) { return display(turn(source(p))); };
    return display({1, 0, 0}) == Point{0, 0, -1} &&
           display({0, 1, 0}) == Point{-1, 0, 0} &&
           display({0, 0, 1}) == Point{0, 1, 0} &&
           rotate({2, 3, 5}) == Point{5, 3, -2};
}

struct Bounds { Point low, high; };
struct Resource {
    Bounds bounds;
    Point tag_start, tag_end;
    std::array<unsigned, 3> visibility;
    std::array<char, 3> tokens;
    Point light_low, light_high;
};

struct Fragment {
    std::array<Point, 4> points{};
    std::size_t count = 0;
};

// Clip a triangle to the synthetic surface x >= 0. Keep vertex winding.
Fragment clip(const std::array<Point, 3> &triangle) {
    Fragment out;
    auto a = triangle.back();
    for (auto b : triangle) {
        if ((a.x < 0 && b.x > 0) || (a.x > 0 && b.x < 0)) {
            out.points[out.count++] = mix(a, b, -a.x / (b.x - a.x));
        }
        if (b.x >= 0) out.points[out.count++] = b;
        a = b;
    }
    return out;
}

enum class Draw { main_view, inset_view, hud };
using Packet = std::array<Draw, 3>;
constexpr Packet sequence{Draw::main_view, Draw::inset_view, Draw::hud};

// One immutable resource per generation. The generation itself is its handle.
// All readers finish on return. An open frame pins the resource until end().
class Renderer {
    enum class Phase { idle, registering, loaded, ready, frame };
    const std::thread::id owner = std::this_thread::get_id();
    Phase phase = Phase::idle;
    std::uint64_t generation = 0;
    Resource resource{};
    std::size_t cursor = 0, draws = 0;
    Packet packet{};

    Status check(std::uint64_t handle, Phase expected) const {
        if (std::this_thread::get_id() != owner) return Status::wrong_thread;
        if (!handle) return Status::invalid;
        if (handle != generation || phase == Phase::idle) return Status::stale;
        return phase == expected ? Status::ok : Status::bad_state;
    }

    Status readable(std::uint64_t handle) const {
        const auto status = check(handle, Phase::ready);
        if (status == Status::bad_state && phase == Phase::frame) return Status::ok;
        return status;
    }

public:
    Status begin(std::uint64_t next) {
        if (std::this_thread::get_id() != owner) return Status::wrong_thread;
        if (phase != Phase::idle) return Status::bad_state;
        if (!next || next <= generation) return Status::invalid;
        generation = next;
        phase = Phase::registering;
        return Status::ok;
    }

    Status load(std::uint64_t handle, const Resource &input) {
        auto status = check(handle, Phase::registering);
        if (status != Status::ok) return status;
        resource = input;
        cursor = 0;
        phase = Phase::loaded;
        return Status::ok;
    }

    Status close(std::uint64_t handle) {
        auto status = check(handle, Phase::loaded);
        if (status == Status::ok) phase = Phase::ready;
        return status;
    }

    Status bounds(std::uint64_t handle, Bounds &out) const {
        auto status = readable(handle);
        if (status == Status::ok) out = resource.bounds;
        return status;
    }

    Status tag(std::uint64_t handle, float fraction, Point &out) const {
        auto status = readable(handle);
        if (status != Status::ok) return status;
        if (!(fraction >= 0 && fraction <= 1)) return Status::invalid;
        out = mix(resource.tag_start, resource.tag_end, fraction);
        return Status::ok;
    }

    Status visible(std::uint64_t handle, unsigned from, unsigned to, bool &out) const {
        auto status = readable(handle);
        if (status != Status::ok) return status;
        if (from >= resource.visibility.size() || to >= resource.visibility.size())
            return Status::invalid;
        out = (resource.visibility[from] & (1u << to)) != 0;
        return Status::ok;
    }

    Status fragment(std::uint64_t handle, const std::array<Point, 3> &triangle,
                    Fragment &out) const {
        auto status = readable(handle);
        if (status == Status::ok) out = clip(triangle);
        return status;
    }

    Status token(std::uint64_t handle, char &out) {
        auto status = readable(handle);
        if (status != Status::ok) return status;
        if (cursor == resource.tokens.size()) return Status::invalid;
        out = resource.tokens[cursor++];
        return Status::ok;
    }

    Status light(std::uint64_t handle, Point position, Point &rgb) const {
        auto status = readable(handle);
        if (status != Status::ok) return status;
        if (!(position.z >= 0 && position.z <= 1)) return Status::invalid;
        rgb = mix(resource.light_low, resource.light_high, position.z);
        return Status::ok;
    }

    Status frame(std::uint64_t handle) {
        auto status = check(handle, Phase::ready);
        if (status != Status::ok) return status;
        phase = Phase::frame;
        draws = 0;
        return Status::ok;
    }

    Status draw(std::uint64_t handle, Draw item) {
        auto status = check(handle, Phase::frame);
        if (status != Status::ok) return status;
        if (draws >= sequence.size() || sequence[draws] != item) return Status::bad_state;
        packet[draws++] = item;
        return Status::ok;
    }

    Status end(std::uint64_t handle, Packet &out) {
        auto status = check(handle, Phase::frame);
        if (status != Status::ok) return status;
        if (draws != sequence.size()) return Status::bad_state;
        out = packet;
        phase = Phase::ready;
        return Status::ok;
    }

    Status retire(std::uint64_t handle) {
        auto status = check(handle, Phase::ready);
        if (status != Status::ok) return status;
        resource = {};
        phase = Phase::idle;
        return Status::ok;
    }
};

bool inspect(Renderer &renderer, std::uint64_t handle) {
    Bounds bounds{};
    Point tag{}, rgb{};
    bool seen = false;
    char token{};
    if (renderer.bounds(handle, bounds) != Status::ok ||
        !(bounds.low == Point{-2, -3, -4} && bounds.high == Point{5, 6, 7}) ||
        renderer.tag(handle, 0.25f, tag) != Status::ok || !(tag == Point{2, 1, 3}) ||
        renderer.tag(handle, 2, tag) != Status::invalid || !(tag == Point{2, 1, 3}) ||
        renderer.visible(handle, 0, 1, seen) != Status::ok || !seen ||
        renderer.visible(handle, 0, 2, seen) != Status::ok || seen ||
        renderer.visible(handle, 3, 0, seen) != Status::invalid ||
        renderer.visible(handle, 1, 32, seen) != Status::invalid ||
        renderer.light(handle, {0, 0, 0.5f}, rgb) != Status::ok || !(rgb == Point{3, 4, 5}) ||
        renderer.light(handle, {0, 0, -1}, rgb) != Status::invalid) return false;
    for (char expected : {'{', 'a', '}'}) {
        if (renderer.token(handle, token) != Status::ok || token != expected) return false;
    }
    if (renderer.token(handle, token) != Status::invalid || token != '}') return false;

    Fragment part{};
    const std::array<Point, 3> crossing{{{-1, 0, 0}, {1, 2, 0}, {1, 0, 2}}};
    const std::array<Point, 4> expected{{{0, 0, 1}, {0, 1, 0}, {1, 2, 0}, {1, 0, 2}}};
    const std::array<Point, 3> hidden{{{-1, 0, 0}, {-2, 2, 0}, {-1, 0, 2}}};
    return renderer.fragment(handle, crossing, part) == Status::ok &&
           part.count == 4 && part.points == expected &&
           renderer.fragment(handle, hidden, part) == Status::ok && part.count == 0;
}

bool submit(Renderer &renderer, std::uint64_t handle) {
    Packet result{};
    Bounds bounds{};
    return renderer.draw(handle, Draw::main_view) == Status::bad_state &&
           renderer.frame(handle) == Status::ok &&
           renderer.frame(handle) == Status::bad_state &&
           renderer.retire(handle) == Status::bad_state &&
           renderer.draw(handle, Draw::hud) == Status::bad_state &&
           renderer.draw(handle, Draw::main_view) == Status::ok &&
           renderer.bounds(handle, bounds) == Status::ok &&
           renderer.draw(handle, Draw::inset_view) == Status::ok &&
           renderer.end(handle, result) == Status::bad_state &&
           renderer.draw(handle, Draw::hud) == Status::ok &&
           renderer.draw(handle, Draw::hud) == Status::bad_state &&
           renderer.end(handle, result) == Status::ok && result == sequence;
}

bool measure(const Renderer &renderer, std::uint64_t handle) {
    // Include loop and validation overhead. Volatile inputs keep the interpolation live.
    volatile float fractions[]{0.25f, 0.75f};
    constexpr int samples = 1024;
    using Clock = std::chrono::steady_clock;
    const auto start = Clock::now();
    for (int i = 0; i < samples; ++i) {
        Point result{};
        if (renderer.tag(handle, fractions[i % 2], result) != Status::ok ||
            result.x != (i % 2 ? 4 : 2)) return false;
    }
    const auto elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now() - start);
    std::printf("QR_QUERIES samples=%d total_ns=%lld\n", samples, static_cast<long long>(elapsed.count()));
    return elapsed.count() >= 0;
}
} // namespace

bool queries_test() noexcept {
    try {
        Renderer renderer;
        Resource input{{{-2, -3, -4}, {5, 6, 7}}, {1, 2, 3}, {5, -2, 3},
                       {3, 7, 6}, {'{', 'a', '}'}, {1, 2, 3}, {5, 6, 7}};
        Bounds bounds{};
        if (!basis_test() || renderer.begin(0) != Status::invalid ||
            renderer.begin(1) != Status::ok || renderer.begin(2) != Status::bad_state ||
            renderer.close(1) != Status::bad_state || renderer.load(1, input) != Status::ok ||
            renderer.load(1, input) != Status::bad_state ||
            renderer.bounds(1, bounds) != Status::bad_state ||
            renderer.frame(1) != Status::bad_state || renderer.close(1) != Status::ok) return false;
        input = {};
        Status foreign{};
        std::thread reader([&] { foreign = renderer.bounds(1, bounds); });
        reader.join();
        if (foreign != Status::wrong_thread || !inspect(renderer, 1) ||
            !submit(renderer, 1) || !submit(renderer, 1) || !measure(renderer, 1) ||
            renderer.retire(1) != Status::ok || renderer.bounds(1, bounds) != Status::stale ||
            renderer.begin(1) != Status::invalid) return false;

        input.tokens[0] = 'b';
        char token{};
        return renderer.begin(2) == Status::ok && renderer.load(2, input) == Status::ok &&
               renderer.close(2) == Status::ok && renderer.frame(1) == Status::stale &&
               renderer.token(1, token) == Status::stale && renderer.token(2, token) == Status::ok &&
               token == 'b' && renderer.bounds(2, bounds) == Status::ok && bounds.high == Point{} &&
               renderer.retire(2) == Status::ok;
    } catch (...) {
        return false;
    }
}
} // namespace qr::v1
