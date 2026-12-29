// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "reconstruction.hpp"
#include <optional>
#include <thread>
#include <vulkan/vulkan_core.h>

namespace qr::render {

// Bound by the render owner independently of the submitted image manifest.
// Issue a fresh nonzero lifetime token for each pinned batch of resources.
struct ReconstructionRoute {
    std::thread::id owner{};
    VkDevice device{};
    std::uint32_t queue_family = VK_QUEUE_FAMILY_IGNORED;
    std::uint64_t lifetime_token{}, frame_id{}, map_generation{};
    dlss::Pass pass = dlss::Pass::off;
    dlss::Extent output{};
    // Supply the configured request independently of manifest data. Absent means legacy.
    std::optional<dlss::Request> request{};
};

// The producer records the role when writing or reserving the image. Lookup
// must obtain it from the pinned resource registry independently of the manifest.
enum class ReconstructionRole {
    unknown, clean_color, noisy_radiance, forward_device_depth, linear_view_depth,
    motion, validity, exposure, output, diffuse, specular, normal_roughness, specular_distance
};

// Snapshot of a live image and its full, identity-swizzled view. Lookup must
// reject sparse, imported or otherwise untrackable bindings. Report the full
// memory requirement in bytes, including padding, and effective view usage.
struct ReconstructionImage {
    std::uint64_t id{}, lifetime_token{}, frame_id{}, map_generation{};
    ReconstructionRole role = ReconstructionRole::unknown;
    VkDevice device{};
    VkImage image{};
    VkImageView view{};
    VkImageType type{};
    VkImageViewType view_type{};
    VkFormat format{}, view_format{};
    VkExtent3D extent{};
    std::uint32_t mip_levels{}, layers{};
    VkSampleCountFlagBits samples{};
    VkImageSubresourceRange range{};
    VkImageUsageFlags usage{}, view_usage{};
    std::uint32_t queue_family = VK_QUEUE_FAMILY_IGNORED;
    VkImageLayout layout{};
    VkDescriptorImageInfo descriptor{};
    VkDeviceMemory allocation{};
    VkDeviceSize offset{}, bytes{}, allocation_bytes{};
};

struct BorrowedImages {
    ReconstructionImage color, depth, motion, validity, exposure, output;
    ReconstructionImage diffuse, specular, normal_roughness, specular_distance;
    dlss::Format depth_format = dlss::Format::invalid;

    BorrowedImages() = default;
    BorrowedImages(const BorrowedImages &) = delete;
    BorrowedImages &operator=(const BorrowedImages &) = delete;
};

struct ReconstructionCallbacks {
    void *context{};
    bool (*lookup)(void *, std::uint64_t, ReconstructionImage &) noexcept = nullptr;
    bool (*consume)(void *, const ReconstructionRoute &, const BorrowedImages &) noexcept = nullptr;
};

namespace reconstruction_detail {

inline VkFormat native_format(dlss::Format format) noexcept {
    switch (format) {
    case dlss::Format::rgba16f: return VK_FORMAT_R16G16B16A16_SFLOAT;
    case dlss::Format::rg16f: return VK_FORMAT_R16G16_SFLOAT;
    case dlss::Format::r8: return VK_FORMAT_R8_UNORM;
    case dlss::Format::d32f: return VK_FORMAT_D32_SFLOAT;
    case dlss::Format::device_r32f:
    case dlss::Format::linear_r32f:
    case dlss::Format::r32f: return VK_FORMAT_R32_SFLOAT;
    default: return VK_FORMAT_UNDEFINED;
    }
}

inline bool matches(const ReconstructionRoute &route, const dlss::Image &slot,
                    const ReconstructionImage &r, ReconstructionRole expected) noexcept {
    if (r.role != expected || r.id != slot.id || r.lifetime_token != route.lifetime_token ||
        r.frame_id != route.frame_id || r.map_generation != route.map_generation ||
        r.device != route.device || r.queue_family != route.queue_family ||
        !r.image || !r.view || !r.allocation || !r.bytes ||
        r.offset > r.allocation_bytes || r.bytes > r.allocation_bytes - r.offset) return false;

    const bool output = expected == ReconstructionRole::output;
    const bool depth = slot.format == dlss::Format::d32f;
    const auto aspect = depth ? VK_IMAGE_ASPECT_DEPTH_BIT : VK_IMAGE_ASPECT_COLOR_BIT;
    const auto required = output ? VK_IMAGE_USAGE_STORAGE_BIT : VK_IMAGE_USAGE_SAMPLED_BIT;
    if (r.type != VK_IMAGE_TYPE_2D || r.view_type != VK_IMAGE_VIEW_TYPE_2D ||
        r.format != native_format(slot.format) || r.view_format != r.format ||
        r.extent.width != slot.extent.width || r.extent.height != slot.extent.height ||
        r.extent.depth != 1 || r.mip_levels != 1 || r.layers != 1 ||
        r.samples != VK_SAMPLE_COUNT_1_BIT || r.range.aspectMask != aspect ||
        r.range.baseMipLevel || r.range.levelCount != 1 ||
        r.range.baseArrayLayer || r.range.layerCount != 1 ||
        !(r.view_usage & required) || (r.view_usage & ~r.usage) ||
        r.descriptor.imageView != r.view || r.descriptor.imageLayout != r.layout) return false;

    if (r.layout == VK_IMAGE_LAYOUT_GENERAL) return true;
    return !output && (r.layout == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL ||
                       (depth && r.layout == VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL));
}

// Both half-open ranges have already been checked against allocation size.
inline bool conflicts(const ReconstructionImage &a, const ReconstructionImage &b) noexcept {
    if (a.image == b.image || a.view == b.view) return true;
    return a.allocation == b.allocation &&
           (a.allocation_bytes != b.allocation_bytes ||
            (a.offset < b.offset + b.bytes && b.offset < a.offset + a.bytes));
}

} // namespace reconstruction_detail

// Render owner only. Lookup and consume are synchronous and must not reenter,
// retain references or mutate the pinned set. The owner establishes barriers
// before this call and keeps resources alive through GPU retirement on every
// path. False rejects the batch. True only reports acceptance by consume.
[[nodiscard]] inline bool borrow_reconstruction_images(
        const ReconstructionRoute route, const dlss::Images images,
        const ReconstructionCallbacks callbacks) noexcept {
    const auto request = route.request.value_or(
        dlss::Request{route.output, true, route.pass == dlss::Pass::rr});
    if (route.owner != std::this_thread::get_id() || !route.device ||
        route.queue_family >= VK_QUEUE_FAMILY_FOREIGN_EXT || !route.lifetime_token ||
        !callbacks.lookup || !callbacks.consume ||
        !(route.output == request.output) || !reconstruction_detail::valid_request(route.pass, request) ||
        !latency::valid_id(route.frame_id) || !latency::valid_id(route.map_generation) ||
        images.frame_id != route.frame_id || images.map_generation != route.map_generation ||
        !dlss::detail::valid(images, route.output, route.pass, request.input_extent())) return false;

    BorrowedImages batch{};
    batch.depth_format = images.depth.format;
    using Role = ReconstructionRole;
    const bool rr = route.pass == dlss::Pass::rr;
    const auto depth_role = images.depth.format == dlss::Format::linear_r32f
                            ? Role::linear_view_depth : Role::forward_device_depth;
    struct Binding { const dlss::Image &slot; ReconstructionImage &native; Role expected; };
    const Binding bindings[] = {
        {images.color, batch.color, rr ? Role::noisy_radiance : Role::clean_color},
        {images.depth, batch.depth, depth_role},
        {images.motion, batch.motion, Role::motion},
        {images.validity, batch.validity, Role::validity},
        {images.exposure, batch.exposure, Role::exposure},
        {images.output, batch.output, Role::output},
        {images.diffuse, batch.diffuse, Role::diffuse},
        {images.specular, batch.specular, Role::specular},
        {images.normal_roughness, batch.normal_roughness, Role::normal_roughness},
        {images.specular_distance, batch.specular_distance, Role::specular_distance}
    };
    for (unsigned i = 0; i < (rr ? 10u : 6u); ++i) {
        const auto &binding = bindings[i];
        auto &r = binding.native;
        if (!callbacks.lookup(callbacks.context, binding.slot.id, r) ||
            !reconstruction_detail::matches(route, binding.slot, r, binding.expected)) return false;
        for (unsigned j = 0; j < i; ++j)
            if (reconstruction_detail::conflicts(r, bindings[j].native)) return false;
    }
    return callbacks.consume(callbacks.context, route, batch);
}

} // namespace qr::render
