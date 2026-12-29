// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <array>
#include <cmath>
#include <cstdint>

namespace qr::dlss {

inline constexpr unsigned contract_version = 1;
// Optional provider negotiation. The v1 manifest and legacy entry points stay strict.
inline constexpr unsigned negotiation_version = 1;
// Optional in-place resizing requires rebuilding provider and consumer
// together. No new fields are carried by the v1 image manifest.
inline constexpr unsigned resize_version = 1;

struct Extent {
    std::uint32_t width = 0, height = 0;
    constexpr bool operator==(Extent b) const { return width == b.width && height == b.height; }
};

inline constexpr Extent input{1280, 720}, performance{2560, 1440}, ultra_performance{3840, 2160};

enum class Quality { performance, ultra_performance, dlaa, ultra_quality, quality, balanced, custom, legacy };
enum class Pass { off, sr, rr };
enum class Status {
    ok, disabled, target, unavailable, unsupported, settings, resolution, setup,
    sequence, temporal, resources, evaluation
};

struct Request {
    Extent output{};
    // sr enables reconstruction. rr prefers a single RR evaluation when supported.
    bool sr = false, rr = false;
    Quality quality = Quality::legacy;
    Extent render{};

    constexpr Extent input_extent() const { return quality == Quality::legacy ? input : render; }
};

struct Bounds {
    Extent minimum{}, optimal{}, maximum{};
};

struct Plan {
    Pass pass = Pass::off;
    Status sr = Status::disabled, rr = Status::disabled;
};

struct Result {
    Status status;
    Pass evaluated = Pass::off;
    // Indicates a completed evaluation, including equal-resolution DLAA.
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
    float motion_scale_x = 1.f / input.width, motion_scale_y = 1.f / input.height;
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
    // Opt in only after checking this exact feature, profile and pair on the
    // bound runtime. A size inside the bounds alone does not imply support.
    virtual bool query(Pass, Quality, Extent /*render*/, Extent /*output*/, Bounds &) noexcept { return false; }
    virtual bool configure_negotiated(Pass, Quality, Extent /*render*/, Extent /*output*/) noexcept {
        return false;
    }
    // Called between recordings only. Verify this exact SR input on the
    // configured profile before accepting it. Refusal leaves the old size
    // usable. Never mutate resources retained by earlier GPU submissions.
    virtual bool resize_sr(Quality, Extent /*render*/, Extent /*output*/) noexcept {
        return false;
    }
protected:
    ~Provider() = default;
};

namespace detail {

constexpr bool valid_output(Extent out) {
    return out.width >= 960 && out.width <= 3840 && out.height >= 540 && out.height <= 2160 &&
           9 * out.width == 16 * out.height;
}

// Match reconstruction_images.gd. Each axis is rounded to the nearest pixel
// at the same scale, so the cross-product error is at most (9 + 16) / 2.
constexpr bool valid_extents(Extent render, Extent out) {
    if (!valid_output(out) || render.width < (out.width + 1) / 3 ||
        render.height < (out.height + 1) / 3 || render.width > out.width ||
        render.height > out.height) return false;
    return 9 * render.width <= 16 * render.height + 12 && 16 * render.height <= 9 * render.width + 12;
}

constexpr Status validate(Request request) {
    const auto out = request.output, render = request.render;
    if (request.quality == Quality::legacy) {
        if (!(out == performance || out == ultra_performance)) return Status::target;
        return render == Extent{} ? Status::ok : Status::resolution;
    }
    if (!valid_output(out)) return Status::target;
    if (!valid_extents(render, out)) return Status::resolution;
    switch (request.quality) {
        case Quality::dlaa: return render == out ? Status::ok : Status::resolution;
        case Quality::custom: return Status::ok;
        case Quality::ultra_quality:
        case Quality::quality:
        case Quality::balanced:
        case Quality::performance:
        case Quality::ultra_performance: return render == out ? Status::resolution : Status::ok;
        default: return Status::settings;
    }
}

constexpr bool contains(const Bounds &b, Extent size) {
    return b.minimum.width && b.minimum.height &&
           b.minimum.width <= size.width && size.width <= b.maximum.width &&
           b.minimum.height <= size.height && size.height <= b.maximum.height;
}

inline bool valid(const Matrix &m) {
    bool nonzero = false;
    for (float x : m) {
        if (!std::isfinite(x)) return false;
        nonzero |= x != 0;
    }
    return nonzero;
}

inline bool valid(const Images &images, Extent output, Pass pass, Extent render = input) {
    if (pass != Pass::sr && pass != Pass::rr) return false;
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
        const Extent expected = i == 4 ? Extent{1, 1} : i == 5 ? output : render;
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
    Extent render{}, output{};
    Bounds sr_bounds{};
    Quality sr_quality = Quality::legacy;
    std::uint64_t last_frame = 0, generation = 0, epoch = 0;
    bool history = false;

    void release() noexcept {
        if (plan.pass != Pass::off) provider->retire(plan.pass);
        plan.pass = Pass::off;
        sr_quality = Quality::legacy;
        sr_bounds = {};
        history = false;
    }

    Status probe(Pass pass, Quality quality, bool negotiated) noexcept {
        if (!provider) return Status::unavailable;
        auto support = provider->support(pass);
        if (support != Status::ok) return support;
        if (negotiated) {
            Bounds bounds{};
            if (!provider->query(pass, quality, render, output, bounds) ||
                !detail::contains(bounds, bounds.optimal)) return Status::settings;
            if (!detail::contains(bounds, render)) return Status::resolution;
            if (pass == Pass::sr) sr_bounds = bounds;
            return Status::ok;
        }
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
        render = request.input_extent();
        if (!request.sr) return plan;
        plan.sr = detail::validate(request);
        if (plan.sr != Status::ok) {
            if (request.rr) plan.rr = plan.sr;
            return plan;
        }
        const bool negotiated = request.quality != Quality::legacy;
        auto quality = request.quality;
        if (!negotiated) quality = output == performance ? Quality::performance : Quality::ultra_performance;
        plan.sr = probe(Pass::sr, quality, negotiated);
        if (request.rr) {
            // Legacy providers require SR first. Negotiated RR can stand alone.
            plan.rr = negotiated || plan.sr == Status::ok ? probe(Pass::rr, quality, negotiated) : plan.sr;
        }
        if (plan.rr == Status::ok) plan.pass = Pass::rr;
        else if (plan.sr == Status::ok) plan.pass = Pass::sr;
        else return plan;
        const bool ready = negotiated ? provider->configure_negotiated(plan.pass, quality, render, output) :
                                        provider->configure(plan.pass, quality, output);
        if (!ready) {
            if (plan.pass == Pass::rr) plan.rr = Status::setup;
            release();
            plan.sr = Status::setup;
        } else if (negotiated && !request.rr && quality != Quality::dlaa && !(render == output)) {
            sr_quality = quality;
        }
        return plan;
    }

    // Render owner only, after the last recording and before binding the
    // next frame. Resizing preserves monotonic IDs and resets temporal data.
    // The feature, quality and output stay fixed for the entire SR lease.
    [[nodiscard]] bool resize_sr(Extent next) noexcept {
        if (plan.pass != Pass::sr || sr_quality == Quality::legacy || next == output ||
                !detail::valid_extents(next, output) || !detail::contains(sr_bounds, next)) return false;
        if (next == render) return true;
        if (!provider->resize_sr(sr_quality, next, output)) return false;
        render = next;
        history = false;
        return true;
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
        if (!(Extent{t.input_width, t.input_height} == render) ||
            !(Extent{t.output_width, t.output_height} == output) ||
            !(std::abs(t.jitter_x_px) <= .5f && std::abs(t.jitter_y_px) <= .5f) ||
            !std::isfinite(t.exposure) || t.exposure <= 0 ||
            !detail::valid(t.world_to_clip) || (!reset && !detail::valid(t.previous_world_to_clip)) ||
            !detail::valid(v.world_to_view) || !detail::valid(v.view_to_world) ||
            !detail::valid(v.view_to_clip) || !detail::valid(v.clip_to_view)) return {Status::temporal};
        if (images.frame_id != last_frame || images.map_generation != generation ||
            !detail::valid(images, output, plan.pass, render)) return {Status::resources};
        const Constants constants{last_frame, generation, epoch, reset, t.jitter_x_px, t.jitter_y_px,
                                  t.exposure, t.world_to_clip,
                                  reset ? t.world_to_clip : t.previous_world_to_clip,
                                  v.world_to_view, v.view_to_world, v.view_to_clip, v.clip_to_view,
                                  1.f / render.width, 1.f / render.height};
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
