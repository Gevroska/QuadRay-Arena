// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "view_packet.hpp"
#include "latency.hpp"
#include "dlss.hpp"

namespace qr::render {
static_assert(dlss::contract_version == 1 && latency::version == 1);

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

// One viewport on its render thread. A borrowed provider must outlive the
// session and defer GPU destruction until the last referencing submission.
// Configure before allocating any targets. When disabled, the caller keeps
// its native renderer and output extent. No simulation calls are made here.
class Reconstruction {
    dlss::Session session_;
    latency::History history_;
    dlss::Extent output_{};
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
        output_ = request.output;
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
        latency::View v{sample.frame_id, sample.map_generation, sample.history_epoch,
                        dlss::input.width, dlss::input.height, output_.width, output_.height,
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
