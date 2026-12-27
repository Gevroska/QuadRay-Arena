// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "latency.hpp"

#ifdef QR_LATENCY_VULKAN
#include <cstring>

namespace qr::latency {

// Use the lower of the instance and physical device API versions. The instance
// must have enabled VK_KHR_get_surface_capabilities2 before this probe.
struct LatencyProbe {
    VkPhysicalDevice physical{};
    uint32_t api_version{};
    bool surface_capabilities2_enabled{};
    const VkExtensionProperties *extensions{};
    uint32_t count{};
    PFN_vkGetPhysicalDeviceFeatures2 features{};
    PFN_vkGetPhysicalDeviceSurfaceCapabilities2KHR surface{};
};

struct LatencyRoute {
    bool single_device{}, single_real_present{}, live_simulation_hooks{};
};

// Both try_create calls borrow valid stock chains for the synchronous call only.
// Empty means use stock. On Vulkan failure the caller decides whether to retry
// stock. VK_SUCCESS always transfers the new handle to the caller, even if a
// subsequent optional step fails. Never create a second handle on success.
class LatencyDevice {
    friend class LatencySession;
    VkPhysicalDevice physical_{};
    PFN_vkGetPhysicalDeviceSurfaceCapabilities2KHR surface_{};
    PFN_vkCreateSemaphore create_{};
    PFN_vkDestroySemaphore destroy_{};
    Device d_{};

    std::optional<VkResult> check_mode(VkSurfaceKHR surface, VkPresentModeKHR mode) const {
        VkPhysicalDeviceSurfaceInfo2KHR input{VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SURFACE_INFO_2_KHR,
                                              nullptr, surface};
        VkLatencySurfaceCapabilitiesNV caps{VK_STRUCTURE_TYPE_LATENCY_SURFACE_CAPABILITIES_NV,
                                            nullptr, 0, nullptr};
        VkSurfaceCapabilities2KHR output{VK_STRUCTURE_TYPE_SURFACE_CAPABILITIES_2_KHR, &caps, {}};
        std::array<VkPresentModeKHR, 32> modes{};
        auto result = surface_(physical_, &input, &output);
        if (result < 0) return result;
        if (result != VK_SUCCESS || !caps.presentModeCount || caps.presentModeCount > modes.size())
            return {};
        const auto capacity = caps.presentModeCount;
        caps.pPresentModes = modes.data();
        result = surface_(physical_, &input, &output);
        if (result < 0) return result;
        if (result != VK_SUCCESS || caps.presentModeCount > capacity || !allows_latency(caps, mode))
            return {};
        return VK_SUCCESS;
    }

public:
    // One instance per device lifetime. Readiness is only for swapchain probing.
    bool ready() const {
        return d_.device && d_.configure && d_.sleep && d_.wait && d_.marker &&
               d_.timings && create_ && destroy_;
    }

    [[nodiscard]] std::optional<VkResult> try_create(
            const LatencyProbe &p, PFN_vkCreateDevice create, PFN_vkGetDeviceProcAddr load,
            const VkDeviceCreateInfo &stock, const VkAllocationCallbacks *allocator, VkDevice &out) {
        if (d_.device || out || !p.physical || p.api_version < VK_API_VERSION_1_2 ||
            !p.surface_capabilities2_enabled || !p.features || !p.surface || !p.extensions ||
            !create || !load || stock.sType != VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO ||
            !stock.ppEnabledExtensionNames || stock.enabledExtensionCount > UINT32_MAX - 2) return {};
        uint32_t revision = 0;
        bool present = false;
        for (uint32_t i = 0; i < p.count; ++i) {
            const auto &e = p.extensions[i];
            if (!std::strcmp(e.extensionName, VK_NV_LOW_LATENCY_2_EXTENSION_NAME))
                revision = e.specVersion;
            if (!std::strcmp(e.extensionName, VK_KHR_PRESENT_ID_EXTENSION_NAME)) present = true;
        }
        if (revision < 2 || !present) return {};
        // Never duplicate the engine's existing feature structs or take over
        // another provider's latency extension.
        for (auto *n = static_cast<const VkBaseInStructure *>(stock.pNext); n; n = n->pNext) {
            if (n->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES ||
                n->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES ||
                n->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRESENT_ID_FEATURES_KHR) return {};
        }
        bool swapchain = false, has_id = false;
        std::vector<const char *> names;
        for (uint32_t i = 0; i < stock.enabledExtensionCount; ++i) {
            auto name = stock.ppEnabledExtensionNames[i];
            if (!name || !std::strcmp(name, VK_NV_LOW_LATENCY_2_EXTENSION_NAME)) return {};
            if (!std::strcmp(name, VK_KHR_SWAPCHAIN_EXTENSION_NAME)) swapchain = true;
            if (!std::strcmp(name, VK_KHR_PRESENT_ID_EXTENSION_NAME)) has_id = true;
            names.push_back(name);
        }
        if (!swapchain) return {};
        if (!has_id) names.push_back(VK_KHR_PRESENT_ID_EXTENSION_NAME);
        names.push_back(VK_NV_LOW_LATENCY_2_EXTENSION_NAME);

        VkPhysicalDevicePresentIdFeaturesKHR id{VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRESENT_ID_FEATURES_KHR,
                                                nullptr, VK_FALSE};
        VkPhysicalDeviceTimelineSemaphoreFeatures timeline{
            VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES, &id, VK_FALSE};
        VkPhysicalDeviceFeatures2 query{VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, &timeline, {}};
        p.features(p.physical, &query);
        if (!timeline.timelineSemaphore || !id.presentId) return {};
        auto info = stock;
        id.pNext = const_cast<void *>(stock.pNext); // Input-only during device creation.
        info.pNext = &timeline;
        info.enabledExtensionCount = uint32_t(names.size());
        info.ppEnabledExtensionNames = names.data();
        VkDevice device{};
        const auto result = create(p.physical, &info, allocator, &device);
        if (result != VK_SUCCESS) return result;
        out = d_.device = device;
        physical_ = p.physical;
        surface_ = p.surface;
        d_.enabled_revision = revision;
        d_.present_id_enabled = d_.timeline_enabled = true;
        d_.configure = PFN_vkSetLatencySleepModeNV(load(device, "vkSetLatencySleepModeNV"));
        d_.sleep = PFN_vkLatencySleepNV(load(device, "vkLatencySleepNV"));
        d_.wait = PFN_vkWaitSemaphores(load(device, "vkWaitSemaphores"));
        d_.marker = PFN_vkSetLatencyMarkerNV(load(device, "vkSetLatencyMarkerNV"));
        d_.timings = PFN_vkGetLatencyTimingsNV(load(device, "vkGetLatencyTimingsNV"));
        create_ = PFN_vkCreateSemaphore(load(device, "vkCreateSemaphore"));
        destroy_ = PFN_vkDestroySemaphore(load(device, "vkDestroySemaphore"));
        return result;
    }
};

// Serialize on the presentation owner. Only the dedicated timeline is owned.
// Keep device, swapchain, dispatch and semaphore allocator alive until close()
// or close_after_device_loss() succeeds, including after a failed open.
// Never wait on the simulation thread.
class LatencySession {
    Reflex reflex_;
    VkDevice device_{};
    VkSemaphore timeline_{};
    PFN_vkDestroySemaphore destroy_{};
    const VkAllocationCallbacks *allocator_{};

    void release_timeline() {
        if (timeline_) destroy_(device_, timeline_, allocator_);
        timeline_ = {};
        device_ = {};
        allocator_ = nullptr;
        destroy_ = nullptr;
    }

public:
    Reflex &reflex() { return reflex_; } // Borrow for markers, pacing, mode and queries only.

    [[nodiscard]] std::optional<VkResult> try_create(
            const LatencyDevice &host, LatencyRoute route, Mode mode, PFN_vkCreateSwapchainKHR create,
            const VkSwapchainCreateInfoKHR &stock, const VkAllocationCallbacks *swap_allocator,
            const VkAllocationCallbacks *semaphore_allocator, VkSwapchainKHR &out) {
        // A failed attempt can retire oldSwapchain. Only attempt with a fresh chain.
        if (timeline_ || out || !host.ready() || !route.single_device || !route.single_real_present ||
            !route.live_simulation_hooks || !create || !stock.surface || stock.oldSwapchain ||
            stock.sType != VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR) return {};
        for (auto *n = static_cast<const VkBaseInStructure *>(stock.pNext); n; n = n->pNext)
            if (n->sType == VK_STRUCTURE_TYPE_SWAPCHAIN_LATENCY_CREATE_INFO_NV) return {};
        const auto support = host.check_mode(stock.surface, stock.presentMode);
        if (support != VK_SUCCESS) return support;

        auto d = host.d_;
        VkSemaphoreTypeCreateInfo type{VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO, nullptr,
                                       VK_SEMAPHORE_TYPE_TIMELINE, 0};
        VkSemaphoreCreateInfo semaphore{VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, &type, 0};
        auto result = host.create_(d.device, &semaphore, semaphore_allocator, &d.timeline);
        if (result != VK_SUCCESS) return result;
        VkSwapchainLatencyCreateInfoNV latency{VK_STRUCTURE_TYPE_SWAPCHAIN_LATENCY_CREATE_INFO_NV,
                                               stock.pNext, VK_TRUE};
        auto info = stock;
        info.pNext = &latency;
        result = create(d.device, &info, swap_allocator, &d.swapchain);
        if (result != VK_SUCCESS) {
            host.destroy_(d.device, d.timeline, semaphore_allocator);
            return result;
        }
        out = d.swapchain;
        device_ = d.device;
        timeline_ = d.timeline;
        allocator_ = semaphore_allocator;
        destroy_ = host.destroy_;
        d.latency_swapchain = true;
        d.single_device = route.single_device;
        d.single_real_present = route.single_real_present;
        d.live_simulation_hooks = route.live_simulation_hooks;
        reflex_.open(d, mode); // Check reflex().available() separately from swapchain success.
        return result;
    }

    [[nodiscard]] bool close() {
        if (!reflex_.close()) return false;
        release_timeline();
        return true;
    }

    // Report external loss through reflex().observe_device_result first.
    // The device handle must still be valid for destroying its children.
    [[nodiscard]] bool close_after_device_loss(VkDevice confirmed_lost_device, Reflex::HostAccess access) {
        if (!timeline_) return true;
        if (!reflex_.close_after_device_loss(confirmed_lost_device, access)) return false;
        release_timeline();
        return true;
    }
};

} // namespace qr::latency
#endif
