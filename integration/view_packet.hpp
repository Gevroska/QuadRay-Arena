// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <array>
#include <cmath>
#include <cstddef>
#include <cstring>

namespace qr::view {
using Matrix = std::array<float, 16>; // Column-major. Multiply by column vectors.

struct Packet {
    Matrix world_to_view{}, view_to_world{}, view_to_clip{}, clip_to_view{}, world_to_clip{};
    float near_plane = 0, far_plane = 0;
};

// QRScene v1 camera prefix. The caller owns the byte range for this call.
// Pure value conversion. Any thread may convert an immutable camera sample.
// View axes are right, down, forward. A positive viewport height maps the
// Vulkan NDC corner (-1,-1) to the top left. Jitter is applied separately.
inline bool decode(const void *source, std::size_t length, float near_plane,
                   float far_plane, Packet &out) noexcept {
    static_assert(sizeof(float) == 4);
    out = {};
    float camera[14];
    if (!source || length < sizeof(camera) || !std::isfinite(near_plane) ||
        !std::isfinite(far_plane) || !(near_plane > 0 && far_plane > near_plane)) return false;
    std::memcpy(camera, source, sizeof(camera));
    for (float sample : camera) if (!std::isfinite(sample)) return false;
    const float tx = camera[12], ty = camera[13];
    if (tx <= 0 || ty <= 0) return false;
    const float *axis[3] = {camera + 6, camera + 9, camera + 3};
    auto dot = [](const float *a, const float *b) {
        return a[0]*b[0] + a[1]*b[1] + a[2]*b[2];
    };
    for (int i = 0; i < 3; ++i) {
        for (int j = 0; j <= i; ++j) {
            const float product = dot(axis[i], axis[j]);
            if (!std::isfinite(product) || std::abs(product - float(i == j)) > 0.0005f) return false;
        }
    }
    const auto left = axis[0], up = axis[1];
    const float forward[3] = {left[1]*up[2] - left[2]*up[1],
                              left[2]*up[0] - left[0]*up[2],
                              left[0]*up[1] - left[1]*up[0]};
    if (dot(forward, axis[2]) < 0.999f) return false;
    Packet view;
    view.near_plane = near_plane;
    view.far_plane = far_plane;
    for (int i = 0; i < 3; ++i) {
        const float sign = i == 2 ? 1.f : -1.f;
        for (int j = 0; j < 3; ++j) {
            view.world_to_view[4*j+i] = sign * axis[i][j];
            view.view_to_world[4*i+j] = sign * axis[i][j];
        }
        view.world_to_view[12+i] = -sign * dot(axis[i], camera);
        view.view_to_world[12+i] = camera[i];
    }
    view.world_to_view[15] = view.view_to_world[15] = 1;
    const float a = far_plane / (far_plane - near_plane);
    const float b = -a * near_plane;
    if (!std::isfinite(a) || !std::isfinite(b) || b == 0) return false;
    view.view_to_clip = {1/tx,0,0,0, 0,1/ty,0,0, 0,0,a,1, 0,0,b,0};
    view.clip_to_view = {tx,0,0,0, 0,ty,0,0, 0,0,0,1/b, 0,0,1,-a/b};
    for (int column = 0; column < 4; ++column)
        for (int row = 0; row < 4; ++row)
            for (int k = 0; k < 4; ++k)
                view.world_to_clip[4*column+row] +=
                    view.view_to_clip[4*k+row] * view.world_to_view[4*column+k];
    for (const auto *matrix : {&view.world_to_view, &view.view_to_clip, &view.clip_to_view, &view.world_to_clip})
        for (float entry : *matrix) if (!std::isfinite(entry)) return false;
    out = view;
    return true;
}
} // namespace qr::view
