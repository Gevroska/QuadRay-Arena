// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <array>
#include <cmath>
#include <cstdint>

namespace qr::dlss {

inline constexpr unsigned contract_version = 1;

struct Extent {
    std::uint32_t width = 0, height = 0;
    constexpr bool operator==(Extent b) const { return width == b.width && height == b.height; }
};

inline constexpr Extent input{1280, 720}, performance{2560, 1440}, ultra_performance{3840, 2160};

enum class Quality { performance, ultra_performance };
enum class Pass { off, sr, rr };
enum class Status {
    ok, disabled, target, unavailable, unsupported, settings, resolution, setup,
    sequence, temporal, resources, evaluation
};

struct Request {
    Extent output{};
    bool sr = false, rr = false;
};

struct Plan {
    Pass pass = Pass::off;
    Status sr = Status::disabled, rr = Status::disabled;
};

struct Result {
    Status status;
    Pass evaluated = Pass::off;
    // RR performs upscaling and denoising together in a single evaluation.
    bool upscaled() const { return evaluated != Pass::off; }
    bool reconstructed() const { return evaluated == Pass::rr; }
};

enum class Format { invalid, rgba16f, rg16f, r8, d32f, device_r32f, linear_r32f, r32f };

// IDs identify distinct, complete images in the bound device, never CPU pointers.
// The render owner supplies a writable output and readable inputs for this frame.
struct Image {
    std::uint64_t id = 0;
    Extent extent{};
    Format format = Format::invalid;
};

struct Images {
    Image color, depth, motion, validity, exposure, output;
    Image diffuse, specular, normal_roughness, specular_distance;
    bool noisy_path_radiance = false;
    std::uint64_t frame_id = 0, map_generation = 0;
};

using Matrix = std::array<float, 16>;

struct Constants {
    std::uint64_t frame_id, map_generation, history_epoch;
    bool reset;
    float jitter_x_px, jitter_y_px, exposure;
    Matrix world_to_clip, previous_world_to_clip;
    Matrix world_to_view, view_to_world, view_to_clip, clip_to_view;
    static constexpr float motion_scale_x = 1.f / input.width, motion_scale_y = 1.f / input.height;
};

// A provider is bound to one initialized device and viewport. It outlives the
// session. No callback may retain CPU references or call back into the session.
struct Provider {
    virtual Status support(Pass) noexcept = 0;
    virtual bool optimal(Pass, Quality, Extent output, Extent &recommended_input) noexcept = 0;
    virtual bool configure(Pass, Quality, Extent output) noexcept = 0;
    virtual bool evaluate(Pass, const Constants &, const Images &) noexcept = 0;
    // Retire partial configurations too. Defer destruction until GPU completion.
    virtual void retire(Pass) noexcept = 0;
protected:
    ~Provider() = default;
};

namespace detail {

inline bool valid(const Matrix &m) {
    bool nonzero = false;
    for (float x : m) {
        if (!std::isfinite(x)) return false;
        nonzero |= x != 0;
    }
    return nonzero;
}

inline bool valid(const Images &images, Extent output, Pass pass) {
    const bool rr = pass == Pass::rr;
    if (images.noisy_path_radiance != rr) return false;
    const Image *slots[] = {&images.color, &images.depth, &images.motion, &images.validity,
                            &images.exposure, &images.output, &images.diffuse, &images.specular,
                            &images.normal_roughness, &images.specular_distance};
    const Format formats[] = {Format::rgba16f, Format::d32f, Format::rg16f, Format::r8,
                              Format::r32f, Format::rgba16f, Format::rgba16f, Format::rgba16f,
                              Format::rgba16f, Format::r32f};
    for (unsigned i = 0; i < (rr ? 10u : 6u); ++i) {
        const auto &image = *slots[i];
        const Extent expected = i == 4 ? Extent{1, 1} : i == 5 ? output : input;
        if (!image.id || !(image.extent == expected)) return false;
        const bool alternate_depth = i == 1 && (image.format == Format::device_r32f ||
                                                   (rr && image.format == Format::linear_r32f));
        if (image.format != formats[i] && !alternate_depth) return false;
        for (unsigned j = 0; j < i; ++j)
            if (slots[j]->id == image.id) return false;
    }
    return true;
}

} // namespace detail

// Render thread only, including destruction. Use a fresh session on device or
// viewport replacement. One increasing real presentation frame ID per attempt.
class Session {
    Provider *provider;
    Plan plan{};
    Extent output{};
    std::uint64_t last_frame = 0, generation = 0, epoch = 0;
    bool history = false;

    void release() noexcept {
        if (plan.pass != Pass::off) provider->retire(plan.pass);
        plan.pass = Pass::off;
        history = false;
    }

    Status probe(Pass pass, Quality quality) const noexcept {
        if (!provider) return Status::unavailable;
        auto support = provider->support(pass);
        if (support != Status::ok) return support;
        Extent recommended{};
        if (!provider->optimal(pass, quality, output, recommended)) return Status::settings;
        return recommended == input ? Status::ok : Status::resolution;
    }

public:
    explicit Session(Provider *bound) noexcept : provider(bound) {}
    Session(const Session &) = delete;
    Session &operator=(const Session &) = delete;
    ~Session() { release(); }

    // Invoke on a settings change or explicit retry, before choosing the scene
    // input. Only preflight rejection can downgrade RR to a clean SR source.
    [[nodiscard]] Plan configure(Request request) noexcept {
        release();
        plan = {};
        output = request.output;
        if (!request.sr) return plan;
        if (!(output == performance || output == ultra_performance)) {
            plan.sr = Status::target;
        } else {
            const auto quality = output == performance ? Quality::performance : Quality::ultra_performance;
            plan.sr = probe(Pass::sr, quality);
            if (plan.sr == Status::ok) {
                if (request.rr) plan.rr = probe(Pass::rr, quality);
                plan.pass = plan.rr == Status::ok ? Pass::rr : Pass::sr;
                if (!provider->configure(plan.pass, quality, output)) {
                    release();
                    plan.sr = Status::setup;
                }
            }
        }
        if (request.rr && plan.sr != Status::ok) plan.rr = plan.sr;
        return plan;
    }

    // Consume the temporal and view packets by value of their fields. The host
    // must keep the actual images alive through GPU completion even on failure.
    template<class Temporal, class View>
    [[nodiscard]] Result evaluate(const Temporal &t, const View &v, const Images &images) noexcept {
        if (plan.pass == Pass::off) return {plan.sr};
        constexpr auto limit = (std::uint64_t{1} << 63) - 1;
        if (t.frame_id <= last_frame || t.frame_id > limit || !t.map_generation ||
            t.map_generation < generation || t.map_generation > limit ||
            !t.history_epoch || t.history_epoch > limit ||
            (t.map_generation == generation && t.history_epoch < epoch)) return {Status::sequence};
        const bool reset = !history || t.reset || t.map_generation != generation ||
                           t.history_epoch != epoch || t.frame_id != last_frame + 1;
        history = false;
        last_frame = t.frame_id;
        generation = t.map_generation;
        epoch = t.history_epoch;
        if (!(Extent{t.input_width, t.input_height} == input) ||
            !(Extent{t.output_width, t.output_height} == output) ||
            !(std::abs(t.jitter_x_px) <= .5f && std::abs(t.jitter_y_px) <= .5f) ||
            !std::isfinite(t.exposure) || t.exposure <= 0 ||
            !detail::valid(t.world_to_clip) || (!reset && !detail::valid(t.previous_world_to_clip)) ||
            !detail::valid(v.world_to_view) || !detail::valid(v.view_to_world) ||
            !detail::valid(v.view_to_clip) || !detail::valid(v.clip_to_view)) return {Status::temporal};
        if (images.frame_id != last_frame || images.map_generation != generation ||
            !detail::valid(images, output, plan.pass)) return {Status::resources};
        const Constants constants{last_frame, generation, epoch, reset, t.jitter_x_px, t.jitter_y_px,
                                  t.exposure, t.world_to_clip,
                                  reset ? t.world_to_clip : t.previous_world_to_clip,
                                  v.world_to_view, v.view_to_world, v.view_to_clip, v.clip_to_view};
        if (!provider->evaluate(plan.pass, constants, images)) {
            if (plan.pass == Pass::rr) plan.rr = Status::evaluation;
            plan.sr = Status::evaluation;
            release();
            return {Status::evaluation};
        }
        history = true;
        return {Status::ok, plan.pass};
    }
};

} // namespace qr::dlss
