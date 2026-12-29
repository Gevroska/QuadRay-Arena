// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "view_packet.hpp"
#include "latency.hpp"
#include "dlss.hpp"

namespace qr::render {
static_assert(dlss::contract_version == 1 && dlss::negotiation_version == 1 && latency::version == 1);

struct Sample {
    std::uint64_t frame_id, map_generation, history_epoch;
    float near_plane, far_plane, exposure;
    bool camera_cut;
};

struct Inputs {
    view::Packet camera;
    latency::TemporalPacket temporal;
    dlss::Pass pass;
};

namespace reconstruction_detail {
// RR may fall back to SR at preflight. Only the selected pass can consume the batch.
constexpr bool valid_request(dlss::Pass pass, const dlss::Request &request) noexcept {
    return request.sr && (pass == dlss::Pass::sr || (pass == dlss::Pass::rr && request.rr)) &&
           dlss::detail::validate(request) == dlss::Status::ok;
}
} // namespace reconstruction_detail

// Godot resource manifest v1. Decode metadata on the render thread before
// resolving engine-owned IDs on the same live device. IDs are not pointers
// or Vulkan handles. A valid packet alone cannot prove resource lifetime.
inline bool decode_request_images(const void *source, std::size_t length, dlss::Pass pass,
                                  const dlss::Request &request, std::uint64_t frame,
                                  std::uint64_t generation, dlss::Images &result) noexcept {
    result = {};
    const auto render = request.input_extent(), output = request.output;
    const bool rr = pass == dlss::Pass::rr;
    const unsigned count = rr ? 10 : 6;
    if (!source || !reconstruction_detail::valid_request(pass, request) || length != 40 + count * 24 ||
        !latency::valid_id(frame) || !latency::valid_id(generation)) return false;
    const auto *bytes = static_cast<const unsigned char *>(source);
    auto u32 = [&](unsigned pos) {
        std::uint32_t value = 0;
        for (unsigned i = 0; i < 4; ++i) value |= std::uint32_t(bytes[pos + i]) << (8 * i);
        return value;
    };
    auto u64 = [&](unsigned pos) { return u32(pos) | (std::uint64_t(u32(pos + 4)) << 32); };
    if (u32(0) != 0x51524901 || u32(4) != (rr ? 2u : 1u) || u64(8) != frame ||
        u64(16) != generation || u32(24) != render.width || u32(28) != render.height ||
        u32(32) != output.width || u32(36) != output.height) return false;
    dlss::Images images{};
    images.noisy_path_radiance = rr;
    images.frame_id = frame;
    images.map_generation = generation;
    dlss::Image *slots[] = {&images.color, &images.depth, &images.motion, &images.validity,
                            &images.exposure, &images.output, &images.diffuse, &images.specular,
                            &images.normal_roughness, &images.specular_distance};
    for (unsigned i = 0; i < count; ++i) {
        const unsigned p = 40 + 24 * i;
        if (u32(p + 20) != 0 || u32(p + 16) > unsigned(dlss::Format::r32f)) return false;
        *slots[i] = {u64(p), {u32(p + 8), u32(p + 12)}, dlss::Format(u32(p + 16))};
    }
    if (images.depth.format != dlss::Format::device_r32f ||
        !dlss::detail::valid(images, output, pass, render)) return false;
    result = images;
    return true;
}

// Original v1 callers always expect the fixed 720p source and one of two targets.
inline bool decode_images(const void *source, std::size_t length, dlss::Pass pass,
                          dlss::Extent output, std::uint64_t frame, std::uint64_t generation,
                          dlss::Images &result) noexcept {
    return decode_request_images(source, length, pass, {output, true, pass == dlss::Pass::rr},
                                 frame, generation, result);
}

// One viewport on its render thread. A borrowed provider must outlive the
// session and defer GPU destruction until the last referencing submission.
// Configure before allocating any targets. When disabled, the caller keeps
// its native renderer and output extent. No simulation calls are made here.
class Reconstruction {
    dlss::Session session_;
    latency::History history_;
    dlss::Request request_{};
    dlss::Pass pass_ = dlss::Pass::off;
    std::optional<Inputs> pending_;

public:
    explicit Reconstruction(dlss::Provider *provider) : session_(provider) {}
    Reconstruction(const Reconstruction &) = delete;
    Reconstruction &operator=(const Reconstruction &) = delete;

    void discard() {
        pending_.reset();
        history_.invalidate();
    }
    [[nodiscard]] dlss::Plan configure(dlss::Request request) {
        discard();
        request_ = request;
        const auto plan = session_.configure(request);
        pass_ = plan.pass;
        return plan;
    }

    // Consume a complete QRScene camera and a pose snapshot in matching
    // triangle order before ray generation. The returned pointer and prior
    // pose array remain valid only until the next non-const call.
    [[nodiscard]] const Inputs *begin(const Sample &sample, const void *camera,
                                      std::size_t length, const std::vector<latency::Triangle> &moving) {
        view::Packet view;
        if (pending_ || pass_ == dlss::Pass::off ||
            !view::decode(camera, length, sample.near_plane, sample.far_plane, view)) {
            discard();
            return nullptr;
        }
        const auto render = request_.input_extent();
        latency::View v{sample.frame_id, sample.map_generation, sample.history_epoch,
                        render.width, render.height, request_.output.width, request_.output.height,
                        sample.exposure, view.world_to_clip};
        const auto packet = history_.prepare(v, moving, sample.camera_cut);
        if (!packet) {
            discard();
            return nullptr;
        }
        pending_ = Inputs{view, *packet, pass_};
        return &*pending_;
    }
    const auto &previous_poses() const { return history_.previous_poses(); }

    // Never recover stale history from a malformed or rejected manifest.
    [[nodiscard]] dlss::Result resolve_packet(std::uint64_t frame_id, const void *packet,
                                              std::size_t length) {
        dlss::Images images;
        if (!pending_ || pending_->temporal.frame_id != frame_id) {
            discard();
            return {dlss::Status::sequence};
        }
        if (!decode_request_images(packet, length, pass_, request_, frame_id,
                                   pending_->temporal.map_generation, images)) {
            discard();
            return {dlss::Status::resources};
        }
        return resolve(frame_id, images);
    }

    // Use only images generated for this exact input. An evaluation error
    // cannot be retried on the same frame or credited as an upscale.
    [[nodiscard]] dlss::Result resolve(std::uint64_t frame_id, const dlss::Images &images) {
        if (!pending_ || pending_->temporal.frame_id != frame_id) {
            discard();
            return {dlss::Status::sequence};
        }
        const auto result = session_.evaluate(pending_->temporal, pending_->camera, images);
        pending_.reset();
        if (result.status == dlss::Status::evaluation) pass_ = dlss::Pass::off;
        if (!result.upscaled()) {
            history_.invalidate();
            return result;
        }
        if (!history_.commit(frame_id)) return {dlss::Status::sequence};
        return result;
    }
};
} // namespace qr::render
