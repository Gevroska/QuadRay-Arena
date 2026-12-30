// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <optional>
#include <unordered_map>
#include <vector>
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#endif
#ifdef QR_LATENCY_VULKAN
#include <vulkan/vulkan_core.h>
#endif

namespace qr::latency {
constexpr unsigned version = 1;

inline bool valid_id(uint64_t id) { return id && id <= INT64_MAX; }

#ifdef _WIN32
// Same counter origin across both processes. Zero denotes an unavailable stamp.
inline uint64_t qpc_us() {
    LARGE_INTEGER hz, ticks;
    if (!QueryPerformanceFrequency(&hz) || !QueryPerformanceCounter(&ticks) ||
        hz.QuadPart <= 0 || ticks.QuadPart <= 0) return 0;
    const uint64_t t = ticks.QuadPart, h = hz.QuadPart;
    if (h > UINT64_MAX / 1000000 || t / h >= UINT64_MAX / 1000000) return 0;
    return t / h * 1000000 + (t % h) * 1000000 / h;
}
#endif

enum class Stage : unsigned {
    simulation_start, input_sample, simulation_end, submit_start, submit_end,
    present_start, present_end, count
};

struct Trace {
    uint64_t frame_id{}, map_generation{};
    std::array<uint64_t, unsigned(Stage::count)> stamps_us{};
    uint64_t input_id{}, input_arrival_us{}, input_consumed_us{};
};

struct CpuIntervals {
    uint64_t frame_id, map_generation, input_id;
    uint64_t simulation_us, handoff_us, submission_us, present_call_us, sample_to_return_us;
    std::optional<uint64_t> queue_age_us, arrival_to_return_us;
};

// Only join stamps captured at their actual source. Never replay IPC stamps as live markers.
inline std::optional<CpuIntervals> correlate(const Trace &trace) {
    const auto &s = trace.stamps_us;
    if (!valid_id(trace.frame_id) || !valid_id(trace.map_generation) || !s[0]) return {};
    for (unsigned i = 1; i < s.size(); ++i)
        if (s[i] < s[i - 1]) return {};
    CpuIntervals out{trace.frame_id, trace.map_generation, trace.input_id, s[2] - s[0],
                     s[3] - s[2], s[4] - s[3], s[6] - s[5], s[6] - s[1], {}, {}};
    if (trace.input_id || trace.input_arrival_us || trace.input_consumed_us) {
        if (!valid_id(trace.input_id) || !trace.input_arrival_us ||
            trace.input_arrival_us > trace.input_consumed_us ||
            trace.input_consumed_us < s[1] || trace.input_consumed_us > s[2]) return {};
        out.queue_age_us = trace.input_consumed_us - trace.input_arrival_us;
        out.arrival_to_return_us = s[6] - trace.input_arrival_us;
    }
    return out;
}

using Matrix = std::array<float, 16>;

struct View {
    uint64_t frame_id{}, map_generation{}, history_epoch{};
    uint32_t input_width{}, input_height{}, output_width{}, output_height{};
    float exposure = 1;
    Matrix world_to_clip{};
};

struct TemporalPacket : View {
    bool reset{};
    float jitter_x_px{}, jitter_y_px{};
    Matrix previous_world_to_clip{};
};

// The caller supplies three world positions in the primary triangle's vertex order.
// Key zero, reused keys and ambiguous matches have no trustworthy previous pose.
struct Triangle {
    uint64_t key{};
    std::array<std::array<float, 3>, 3> vertices{};
};

struct alignas(16) PreviousPose {
    std::array<std::array<float, 4>, 3> vertices{};
};
static_assert(sizeof(PreviousPose) == 48);

struct alignas(16) MotionParams {
    Matrix current, previous;
    uint32_t world_count, moving_count;
    float jitter_x_px, jitter_y_px;
    uint32_t reset, reserved;
    uint64_t frame_id;
};
static_assert(sizeof(MotionParams) == 160);

inline MotionParams motion_params(const TemporalPacket &p, uint32_t world, uint32_t moving) {
    return {p.world_to_clip, p.previous_world_to_clip, world, moving, p.jitter_x_px,
            p.jitter_y_px, uint32_t(p.reset), 0, p.frame_id};
}

// One owner per view. Advance only after successful reconstruction of a real frame.
class History {
    using Poses = std::unordered_map<uint64_t, PreviousPose>;
    Poses poses_, staged_;
    View prior_{}, pending_{};
    uint32_t phase_ = 0, pending_phase_ = 0;
    uint64_t last_id_ = 0, last_map_ = 0, last_epoch_ = 0;
    std::vector<PreviousPose> matched_;

    static float halton(uint32_t n, unsigned base) {
        float v = 0, step = 1;
        while (n) {
            step /= base;
            v += step * (n % base);
            n /= base;
        }
        return v - 0.5f;
    }

    static bool valid(const View &v) {
        if (!valid_id(v.frame_id) || !valid_id(v.map_generation) || !valid_id(v.history_epoch) ||
            !v.input_width || !v.input_height || !v.output_width || !v.output_height ||
            v.output_width > 16384 || v.output_height > 16384 ||
            v.input_width > v.output_width || v.input_height > v.output_height ||
            !std::isfinite(v.exposure) || v.exposure <= 0) return false;
        for (auto f : v.world_to_clip) if (!std::isfinite(f)) return false;
        for (unsigned row = 0; row < 4; ++row) {
            bool nonzero = false;
            for (unsigned col = 0; col < 4; ++col)
                nonzero |= v.world_to_clip[col * 4 + row] != 0;
            if (!nonzero) return false;
        }
        return true;
    }

public:
    void invalidate() {
        prior_ = pending_ = {};
        matched_.clear();
        poses_.clear();
        staged_.clear();
    }

    std::optional<TemporalPacket> prepare(const View &v, const std::vector<Triangle> &moving,
                                          bool cut = false) {
        if (pending_.frame_id || !valid(v) || v.frame_id <= last_id_ ||
            v.map_generation < last_map_ ||
            (v.map_generation == last_map_ && v.history_epoch < last_epoch_)) {
            invalidate();
            return {};
        }
        TemporalPacket p{};
        static_cast<View &>(p) = v;
        p.reset = cut || !prior_.frame_id || prior_.frame_id + 1 != v.frame_id ||
                  prior_.map_generation != v.map_generation || prior_.history_epoch != v.history_epoch ||
                  prior_.input_width != v.input_width || prior_.input_height != v.input_height ||
                  prior_.output_width != v.output_width || prior_.output_height != v.output_height;
        p.previous_world_to_clip = p.reset ? v.world_to_clip : prior_.world_to_clip;
        const double ratio = double(v.output_width) / v.input_width;
        const auto period = uint32_t(std::round(8 * ratio * ratio));
        pending_phase_ = p.reset ? 1u : phase_ % period + 1u;
        p.jitter_x_px = halton(pending_phase_, 2);
        p.jitter_y_px = halton(pending_phase_, 3);

        staged_.clear();
        matched_.assign(moving.size(), {});
        for (const auto &t : moving) {
            if (!t.key) continue;
            auto [it, fresh] = staged_.try_emplace(t.key);
            auto &dst = it->second.vertices;
            if (!fresh) {
                dst = {};
                continue;
            }
            dst[0][3] = 1;
            for (unsigned i = 0; i < 3; ++i)
                for (unsigned j = 0; j < 3; ++j) {
                    const float f = t.vertices[i][j];
                    if (std::isfinite(f)) dst[i][j] = f;
                    else dst[0][3] = 0;
                }
        }
        if (!p.reset) {
            for (size_t i = 0; i < moving.size(); ++i) {
                const auto key = moving[i].key;
                auto it = poses_.find(key);
                if (it != poses_.end() && staged_.at(key).vertices[0][3])
                    matched_[i] = it->second;
            }
        }
        last_id_ = v.frame_id;
        last_map_ = v.map_generation;
        last_epoch_ = v.history_epoch;
        pending_ = v;
        return p;
    }

    const std::vector<PreviousPose> &previous_poses() const { return matched_; }

    bool commit(uint64_t id) {
        if (!id || id != pending_.frame_id) {
            invalidate();
            return false;
        }
        prior_ = pending_;
        pending_ = {};
        phase_ = pending_phase_;
        poses_.swap(staged_);
        return true;
    }
};

#ifdef QR_LATENCY_VULKAN
enum class Mode { off, on, boost };

struct Device {
    VkDevice device{};
    VkSwapchainKHR swapchain{};
    VkSemaphore timeline{}; // Fresh, zero-valued and reserved for this swapchain.
    PFN_vkSetLatencySleepModeNV configure{};
    PFN_vkLatencySleepNV sleep{};
    PFN_vkWaitSemaphores wait{};
    PFN_vkSetLatencyMarkerNV marker{};
    PFN_vkGetLatencyTimingsNV timings{};
    uint32_t enabled_revision{};
    bool latency_swapchain{}, present_id_enabled{}, timeline_enabled{};
    bool single_device{}, single_real_present{}, live_simulation_hooks{};

    bool supported() const {
        return enabled_revision >= 2 && device && swapchain && timeline && configure && sleep &&
               wait && marker && timings && latency_swapchain && present_id_enabled &&
               timeline_enabled && single_device && single_real_present && live_simulation_hooks;
    }
};

inline bool allows_latency(const VkLatencySurfaceCapabilitiesNV &caps, VkPresentModeKHR mode) {
    if (!caps.pPresentModes || caps.sType != VK_STRUCTURE_TYPE_LATENCY_SURFACE_CAPABILITIES_NV)
        return false;
    for (uint32_t i = 0; i < caps.presentModeCount; ++i)
        if (caps.pPresentModes[i] == mode) return true;
    return false;
}

// These intervals use only NV driver timestamps in microseconds, never the host QPC epoch.
struct DriverIntervals {
    uint64_t frame_id;
    std::optional<uint64_t> gpu_render_us, driver_us, os_queue_us;
};

// The render owner charges a fresh callback slot only after successful
// detach. A stable interval earns back one retry. Never accumulate credit
// while healthy or count a simulation-only marker, polling or a stale receipt.
class RecoveryBudget {
    unsigned used_{}, progress_{}, cooldown_{}, warmups_{};
    uint64_t drained_us_{}, last_us_{};
public:
    static constexpr unsigned limit = 8;
    static constexpr unsigned interval = 64;
    static constexpr unsigned slots = 8192;
    bool available() const noexcept { return used_ < limit; }
    // Pass a nonzero monotonic stamp only after confirmed timeout recovery.
    unsigned charge(uint64_t recovered_timeout_us = 0) noexcept {
        if (available()) {
            ++used_;
            // A burst of slow scenes must not consume all callbacks in a
            // few frames. Leave the first retry immediate, then let normal
            // presentation continue for 4, 8, 16, 32 or 64 fresh scenes.
            cooldown_ = used_ < 2 ? 0 : 1u << std::min(used_, 6u);
            warmups_ = 0;
            drained_us_ = last_us_ = (used_ == 2 || used_ == 3) ? recovered_timeout_us : 0;
        }
        return used_;
    }
    // Called only for a successful, fresh, untagged main-chain warmup.
    // This never repays debt or changes the simulation cadence.
    bool ready_after_warmup(uint64_t now_us = 0) noexcept {
        if (!cooldown_) return true;
        if (drained_us_) {
            // Missing or regressing stamps disable early retry for this charge.
            if (now_us < last_us_) {
                drained_us_ = 0;
            } else {
                last_us_ = now_us;
                if (++warmups_ >= 3 && now_us - drained_us_ >= 200000) {
                    cooldown_ = 0;
                    return true;
                }
            }
        }
        --cooldown_;
        return false;
    }
    void presented() noexcept {
        if (used_ && ++progress_ == interval) {
            --used_;
            progress_ = 0;
        }
    }
};

class Reflex {
    friend class Diagnostics;
    friend class LatencySession;
    Device d_{};
    uint64_t configuration_{}; // Survives close and reopen, including handle reuse.
    Mode mode_{};
    uint64_t serial_{}, id_{};
    // Only increasing frame IDs can be spent. Keep every discarded ID
    // through this swapchain lifetime even after the retry budget recovers.
    std::array<uint64_t, RecoveryBudget::slots> discarded_{};
    unsigned discarded_count_{};
    bool discarded(uint64_t id) const noexcept {
        return std::binary_search(discarded_.begin(), discarded_.begin() + discarded_count_, id);
    }
    unsigned next_ = unsigned(Stage::count);
    bool active_{}, pending_{}, failed_{}, lost_{}, chosen_{}, timed_out_{};

    bool success(VkResult result) {
        observe_device_result(d_.device, result);
        return result == VK_SUCCESS;
    }

    void reset() {
        d_ = {};
        serial_ = id_ = 0;
        discarded_count_ = 0;
        next_ = unsigned(Stage::count);
        active_ = pending_ = failed_ = lost_ = chosen_ = timed_out_ = false;
    }

    bool ready(uint64_t timeout_ns, bool *expired = nullptr) {
        VkSemaphoreWaitInfo info{VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO, nullptr, 0,
                                 1, &d_.timeline, &serial_};
        const VkResult result = d_.wait(d_.device, &info, timeout_ns);
        // A zero-time poll can prolong an existing timeout, never start one.
        timed_out_ = result == VK_TIMEOUT && (timeout_ns || timed_out_);
        if (expired && timeout_ns && result == VK_TIMEOUT) *expired = true;
        if (!success(result)) return false;
        pending_ = false;
        return true;
    }

    // Keep an explicit Off structure during fault recovery and teardown.
    // This avoids a local Windows crash observed with a null argument.
    VkResult disable_mode() {
        VkLatencySleepModeInfoNV info{VK_STRUCTURE_TYPE_LATENCY_SLEEP_MODE_INFO_NV, nullptr,
                                      VK_FALSE, VK_FALSE, 0};
        return d_.configure(d_.device, d_.swapchain, &info);
    }
    bool fault() {
        active_ = false;
        if (d_.device) {
            failed_ = true;
            if (!lost_) success(disable_mode());
        }
        return false;
    }

    void emit(VkLatencyMarkerNV event) {
        VkSetLatencyMarkerInfoNV info{VK_STRUCTURE_TYPE_SET_LATENCY_MARKER_INFO_NV,
                                     nullptr, id_, event};
        d_.marker(d_.device, d_.swapchain, &info);
    }

public:
    Reflex() = default;
    Reflex(const Reflex &) = delete;
    Reflex &operator=(const Reflex &) = delete;

    bool available() const { return active_; }
    bool device_lost() const { return lost_; }

    // The host can also observe loss on another call, e.g. queue submission.
    // Serialize this notification with all other calls on the same instance.
    void observe_device_result(VkDevice device, VkResult result) {
        if (device && device == d_.device && result == VK_ERROR_DEVICE_LOST) {
            active_ = false;
            failed_ = lost_ = true;
        }
    }

    // All handles and dispatch pointers are borrowed. Close before swapchain teardown.
    bool open(const Device &d, Mode mode) {
        if (d_.device || !d.supported()) return false;
        d_ = d;
        return set_mode(mode);
    }

    bool set_mode(Mode mode) {
        if (!d_.device || failed_ || pending_ || next_ != unsigned(Stage::count) ||
            (mode != Mode::off && mode != Mode::on && mode != Mode::boost)) return fault();
        VkLatencySleepModeInfoNV info{VK_STRUCTURE_TYPE_LATENCY_SLEEP_MODE_INFO_NV, nullptr,
                                      mode != Mode::off, mode == Mode::boost, 0};
        if (!success(d_.configure(d_.device, d_.swapchain, &info))) return fault();
        mode_ = mode;
        ++configuration_;
        active_ = true;
        return true;
    }

    // Exactly once before sampling input. Never run on the gameplay clock owner.
    // Only a timed-out wait reports expiry. Its signal still needs draining on close.
    bool begin(uint64_t id, uint64_t timeout_ns, bool *expired = nullptr) {
        if (expired) *expired = false;
        if (!active_) return false;
        if (!valid_id(id) || id <= id_ || next_ != unsigned(Stage::count) ||
            !timeout_ns || timeout_ns > 50000000) return fault();
        id_ = id;
        VkLatencySleepInfoNV info{VK_STRUCTURE_TYPE_LATENCY_SLEEP_INFO_NV, nullptr,
                                  d_.timeline, ++serial_};
        if (!success(d_.sleep(d_.device, d_.swapchain, &info))) return fault();
        pending_ = true;
        if (!ready(timeout_ns, expired)) return fault();
        chosen_ = false;
        next_ = 0;
        return true;
    }

    // The pacing owner may reserve a floor before the simulation ID is known.
    // Commit once before the first marker, keeping the same timeline signal.
    [[nodiscard]] bool choose_unmarked(uint64_t floor, uint64_t actual) noexcept {
        if (!active_ || pending_ || chosen_ || next_ != unsigned(Stage::simulation_start) ||
            floor != id_ || actual < floor || !valid_id(actual)) return false;
        id_ = actual;
        chosen_ = true;
        return true;
    }

    // Render owner only, after callback removal and pace drain. Only an
    // ended, unbound simulation may be retired this way. Preserve both
    // ID watermarks. No presentation or additional marker is produced.
    [[nodiscard]] bool discard_simulated(uint64_t id) noexcept {
        if (!active_ || failed_ || lost_ || pending_ || !id || id != id_ ||
            next_ != unsigned(Stage::submit_start) || discarded_count_ == discarded_.size()) return false;
        discarded_[discarded_count_++] = id;
        next_ = unsigned(Stage::count);
        return true;
    }

    bool mark(uint64_t id, Stage stage) {
        constexpr VkLatencyMarkerNV events[] = {
            VK_LATENCY_MARKER_SIMULATION_START_NV, VK_LATENCY_MARKER_INPUT_SAMPLE_NV,
            VK_LATENCY_MARKER_SIMULATION_END_NV, VK_LATENCY_MARKER_RENDERSUBMIT_START_NV,
            VK_LATENCY_MARKER_RENDERSUBMIT_END_NV, VK_LATENCY_MARKER_PRESENT_START_NV,
            VK_LATENCY_MARKER_PRESENT_END_NV
        };
        if (!active_) return false;
        if (id != id_ || unsigned(stage) != next_ || next_ >= unsigned(Stage::count))
            return fault();
        emit(events[next_++]);
        return true;
    }

    bool click(uint64_t id) {
        if (!active_ || id != id_ || next_ != unsigned(Stage::simulation_end)) return false;
        emit(VK_LATENCY_MARKER_TRIGGER_FLASH_NV);
        return true;
    }

private:
    template<class Visitor>
    void visit_reports(Visitor visit) const {
        std::array<VkLatencyTimingsFrameReportNV, 64> reports{};
        for (auto &r : reports) r.sType = VK_STRUCTURE_TYPE_LATENCY_TIMINGS_FRAME_REPORT_NV;
        VkGetLatencyMarkerInfoNV info{VK_STRUCTURE_TYPE_GET_LATENCY_MARKER_INFO_NV,
                                     nullptr, uint32_t(reports.size()), reports.data()};
        d_.timings(d_.device, d_.swapchain, &info);
        if (info.timingCount > reports.size()) return;
        auto delta = [](uint64_t a, uint64_t b) -> std::optional<uint64_t> {
            if (!a || b < a) return {};
            return b - a;
        };
        for (unsigned i = 0; i < info.timingCount; ++i) {
            const auto &r = reports[i];
            visit(DriverIntervals{r.presentID, delta(r.gpuRenderStartTimeUs, r.gpuRenderEndTimeUs),
                                  delta(r.driverStartTimeUs, r.driverEndTimeUs),
                                  delta(r.osRenderQueueStartTimeUs, r.osRenderQueueEndTimeUs)});
        }
    }

public:
    // Supply a known completed presentation ID. A reservation floor or
    // skipped ID may match an unrelated driver record. Diagnostics checks
    // the frame trace before accepting a report.
    std::optional<DriverIntervals> query(uint64_t id) const {
        if (!active_ || !valid_id(id) || id > id_ || discarded(id) ||
            (id == id_ && next_ != unsigned(Stage::count))) return {};
        std::optional<DriverIntervals> result;
        visit_reports([&](const DriverIntervals &report) {
            if (!result && report.frame_id == id) result = report;
        });
        return result;
    }

    // On failure keep handles alive, retry after the signal or use device-loss teardown.
    bool close() {
        active_ = false;
        timed_out_ = false; // Retirement cancels recovery even if the drain needs retries.
        if (!d_.device) return true;
        if (lost_ || (pending_ && !ready(0))) return false;
        if (!success(disable_mode())) return false;
        reset();
        return true;
    }

    enum class HostAccess { busy, quiescent };

    // Only the host can confirm the lost device and that all external users
    // have stopped. An ordinary timeout never authorizes skipping the signal.
    [[nodiscard]] bool close_after_device_loss(VkDevice confirmed_lost_device, HostAccess access) {
        if (!lost_ || d_.device != confirmed_lost_device || access != HostAccess::quiescent)
            return false;
        reset();
        return true;
    }
};

struct Distribution {
    size_t count{};
    std::optional<uint64_t> median_us, p95_us, p99_us;
};

struct RunSummary {
    uint64_t map_generation{}, dropped{};
    Mode mode{};
    Distribution simulation, handoff, submission, present_call, sample_to_return;
    Distribution queue_age, arrival_to_return, gpu_render, driver, os_queue;
};

// Render owner only. The borrowed Reflex must outlive the run. Reset between
// frames on map, profile, graphics or device changes and before each comparison.
// Only source-local intervals are measured. Present return is not display time.
class Diagnostics {
    struct Sample {
        CpuIntervals cpu;
        DriverIntervals driver;
    };
    const Reflex *source_{};
    uint64_t configuration_{}, map_{}, last_id_{}, dropped_{};
    Mode mode_{};
    std::vector<Sample> samples_;

    bool current() const {
        return source_ && source_->available() && configuration_ == source_->configuration_;
    }

public:
    static constexpr size_t capacity = 4096;

    bool reset(const Reflex &source, uint64_t map_generation) {
        samples_.clear();
        source_ = nullptr;
        map_ = last_id_ = dropped_ = 0;
        mode_ = Mode::off;
        if (!valid_id(map_generation) || !source.available() ||
            source.next_ != unsigned(Stage::count)) return false;
        samples_.reserve(capacity);
        source_ = &source;
        configuration_ = source.configuration_;
        mode_ = source.mode_;
        map_ = map_generation;
        last_id_ = source.id_;
        return true;
    }

    // Call once after the real present-end marker, before the next begin.
    // Count malformed or excess traces once. Ignore duplicates and foreign IDs.
    bool record(const Trace &trace) {
        if (!current() || trace.map_generation != map_ || trace.frame_id <= last_id_ ||
            trace.frame_id != source_->id_ || source_->discarded(trace.frame_id) ||
            source_->next_ != unsigned(Stage::count)) return false;
        last_id_ = trace.frame_id;
        auto cpu = correlate(trace);
        if (!cpu || samples_.size() == capacity) {
            ++dropped_;
            return false;
        }
        samples_.push_back({*cpu, {last_id_, {}, {}, {}}});
        return true;
    }

    // One nonblocking timing query. Late reports may fill individual missing
    // fields. Never overwrite the first valid measurement for an interval.
    bool poll() {
        if (!current()) return false;
        if (!samples_.empty()) source_->visit_reports([&](const DriverIntervals &r) {
            auto it = std::lower_bound(samples_.begin(), samples_.end(), r.frame_id,
                [](const Sample &s, uint64_t id) { return s.cpu.frame_id < id; });
            if (it == samples_.end() || it->cpu.frame_id != r.frame_id) return;
            auto &d = it->driver;
            if (!d.gpu_render_us) d.gpu_render_us = r.gpu_render_us;
            if (!d.driver_us) d.driver_us = r.driver_us;
            if (!d.os_queue_us) d.os_queue_us = r.os_queue_us;
        });
        return true;
    }

    // Snapshot outside the measured frame loop. Each interval has its own
    // denominator and nearest ranks, including genuine zero durations.
    RunSummary summary() const {
        std::vector<uint64_t> values;
        values.reserve(samples_.size());
        auto metric = [&](auto part, auto member) {
            values.clear();
            for (const auto &s : samples_) {
                std::optional<uint64_t> us = (s.*part).*member;
                if (us) values.push_back(*us);
            }
            if (values.empty()) return Distribution{};
            std::sort(values.begin(), values.end());
            auto rank = [&](size_t p) { return values[(values.size() * p - 1) / 100]; };
            return Distribution{values.size(), rank(50), rank(95), rank(99)};
        };
        return {map_, dropped_, mode_,
                metric(&Sample::cpu, &CpuIntervals::simulation_us),
                metric(&Sample::cpu, &CpuIntervals::handoff_us),
                metric(&Sample::cpu, &CpuIntervals::submission_us),
                metric(&Sample::cpu, &CpuIntervals::present_call_us),
                metric(&Sample::cpu, &CpuIntervals::sample_to_return_us),
                metric(&Sample::cpu, &CpuIntervals::queue_age_us),
                metric(&Sample::cpu, &CpuIntervals::arrival_to_return_us),
                metric(&Sample::driver, &DriverIntervals::gpu_render_us),
                metric(&Sample::driver, &DriverIntervals::driver_us),
                metric(&Sample::driver, &DriverIntervals::os_queue_us)};
    }
};
#endif
} // namespace qr::latency
