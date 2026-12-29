// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace qr::view {
// Call on any thread with immutable packet bytes and a path_scene material
// mask for this call. The caller supplies separate storage for triangle IDs.
// Validate the full moving mesh before writing any IDs, even on a short buffer.
inline bool actor_mesh(const std::uint8_t *data, std::size_t bytes,
                       const std::uint8_t *kinds, std::size_t materials, std::int32_t offset,
                       std::int32_t *out, std::size_t capacity, std::size_t &used) noexcept {
    used = 0;
    constexpr std::size_t vertex = 40, triangle = 3 * vertex;
    constexpr std::uint8_t emissive = 1, sky_aperture = 2, static_only = 3;
    if ((!data && bytes) || bytes % triangle || !kinds || !materials || offset < 0 ||
        (!out && capacity)) return false;
    const auto count = bytes / triangle;
    if (count && count - 1 > std::size_t(INT32_MAX - offset)) return false;
    // Little-endian, potentially unaligned. Compare binary32 magnitudes as
    // integers so infinities and all NaN payloads fail even under fast math.
    auto word = [](const std::uint8_t *p) {
        return std::uint32_t(p[0]) | (std::uint32_t(p[1]) << 8) |
               (std::uint32_t(p[2]) << 16) | (std::uint32_t(p[3]) << 24);
    };
    auto magnitude = [word](const std::uint8_t *p) { return word(p) & 0x7fffffffu; };
    constexpr std::uint32_t position = 0x48000000, uv = 0x49800000, normal = 0x3f8147ae;
    std::size_t sources = 0;
    for (std::size_t start = 0; start < bytes; start += triangle) {
        const auto material = word(data + start + 20);
        if (material >= materials) return false;
        const auto kind = kinds[material];
        if (kind == sky_aperture || kind == static_only) return false;
        if (kind == emissive && ++sources > capacity) return false;
        for (std::size_t i = 0; i < triangle; i += vertex) {
            const auto *v = data + start + i;
            if (word(v + 20) != material ||
                magnitude(v) > position || magnitude(v + 4) > position || magnitude(v + 8) > position ||
                magnitude(v + 12) > uv || magnitude(v + 16) > uv ||
                magnitude(v + 28) > normal || magnitude(v + 32) > normal || magnitude(v + 36) > normal)
                return false;
        }
    }
    if (sources) {
        for (std::size_t i = 0; i < count; ++i)
            if (kinds[word(data + i * triangle + 20)] == emissive)
                out[used++] = offset + std::int32_t(i);
    }
    return true;
}

// Immutable raster packet on any thread. All byte offsets include the
// 64-byte prefix. Stop at the first draw header and ignore non-position fields.
inline bool same_positions(const std::uint8_t *data, std::size_t bytes, std::size_t a,
                           std::size_t b, std::size_t count) noexcept {
    constexpr std::size_t stride = 32;
    if (!data || !count || a < 64 || b < 64 || a % stride || b % stride || bytes % stride ||
        a > bytes || b > bytes || count > (bytes - a) / stride || count > (bytes - b) / stride)
        return false;
    for (std::size_t i = 0; i < count; ++i)
        if (std::memcmp(data + a + i * stride, data + b + i * stride, 12) != 0) return false;
    return true;
}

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
