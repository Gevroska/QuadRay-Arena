// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "dlss.hpp"
#include <cstring>
#include <vulkan/vulkan_core.h>

namespace qr::render {

inline constexpr unsigned reconstruction_startup_version = 1;

// Borrow the complete enumeration and the engine's exact enabled list for one
// synchronous call. The host owns the Vulkan handles and all provider state.
struct ReconstructionInventory {
    VkResult result = VK_ERROR_INITIALIZATION_FAILED;
    const VkExtensionProperties *available{};
    std::uint32_t count{};
};

struct ReconstructionHostExtensions {
    const char *const *names{};
    std::uint32_t count{};
};

enum class ReconstructionExtensionStatus {
    unavailable, prerequisite, inventory, discovery, invalid_name, missing, capacity, requested
};

// Bounded storage for names the host needs to append. No pointers into the
// enumeration or provider survive discovery. Only the active prefix is valid.
class ReconstructionExtensions final {
public:
    static constexpr std::uint32_t capacity = 64;
    ReconstructionExtensionStatus sr{}, rr{};

    ReconstructionExtensions() = default;
    ReconstructionExtensions(const ReconstructionExtensions &) = delete;
    ReconstructionExtensions &operator=(const ReconstructionExtensions &) = delete;
    std::uint32_t count() const noexcept { return size_; }
    const char *const *names() const noexcept { return size_ ? pointers_ : nullptr; }

private:
    friend class ReconstructionExtensionSink;
    friend class ReconstructionStartup;
    char storage_[capacity][VK_MAX_EXTENSION_NAME_SIZE]{};
    const char *pointers_[capacity]{};
    std::uint32_t size_{};

    void invalidate() noexcept {
        size_ = 0;
        sr = rr = ReconstructionExtensionStatus::unavailable;
    }
};

// The provider can supply temporary strings. Do not retain the sink or call
// back into discovery. A rejected name poisons only the current feature.
class ReconstructionExtensionSink final {
    friend class ReconstructionStartup;
    using Status = ReconstructionExtensionStatus;
    ReconstructionExtensions &list_;
    ReconstructionInventory inventory_;
    ReconstructionHostExtensions stock_;
    Status state_ = Status::requested;

    ReconstructionExtensionSink(ReconstructionExtensions &list, ReconstructionInventory inv,
                                ReconstructionHostExtensions stock) noexcept
        : list_(list), inventory_(inv), stock_(stock) {}

    static bool valid(const char *s) noexcept {
        if (!s || std::strncmp(s, "VK_", 3) != 0) return false;
        for (unsigned i = 3; i < VK_MAX_EXTENSION_NAME_SIZE; ++i) {
            const char c = s[i];
            if (!c) return i > 3;
            if (!(('a' <= c && c <= 'z') || ('A' <= c && c <= 'Z') ||
                  ('0' <= c && c <= '9') || c == '_')) return false;
        }
        return false;
    }

    bool reject(Status reason) noexcept {
        state_ = reason;
        return false;
    }

public:
    ReconstructionExtensionSink(const ReconstructionExtensionSink &) = delete;
    ReconstructionExtensionSink &operator=(const ReconstructionExtensionSink &) = delete;

    bool add(const char *name, std::uint32_t minimum = 0) noexcept {
        if (state_ != Status::requested) return false;
        if (!valid(name)) return reject(Status::invalid_name);
        // Check the requested revision even for stock and previously seen names.
        bool available = false;
        for (std::uint32_t i = 0; i < inventory_.count; ++i) {
            const auto &entry = inventory_.available[i];
            if (entry.specVersion >= minimum && std::strcmp(entry.extensionName, name) == 0) {
                available = true;
                break;
            }
        }
        if (!available) return reject(Status::missing);
        for (std::uint32_t i = 0; i < stock_.count; ++i)
            if (std::strcmp(stock_.names[i], name) == 0) return true;
        for (std::uint32_t i = 0; i < list_.size_; ++i)
            if (std::strcmp(list_.pointers_[i], name) == 0) return true;
        if (list_.size_ == list_.capacity) return reject(Status::capacity);
        const auto index = list_.size_++;
        std::memcpy(list_.storage_[index], name, std::strlen(name) + 1);
        list_.pointers_[index] = list_.storage_[index];
        return true;
    }
};

struct ReconstructionDiscovery {
    void *context{};
    bool (*instance)(void *, dlss::Pass, ReconstructionExtensionSink &) noexcept = nullptr;
    bool (*device)(void *, dlss::Pass, VkPhysicalDevice, ReconstructionExtensionSink &) noexcept = nullptr;
};

// One startup owner from instance discovery to reset. Its callbacks and
// context must remain live until reset. Replace the device list on each GPU
// query and both lists on instance change. Never infer support from a request.
class ReconstructionStartup final {
    using Status = ReconstructionExtensionStatus;
    ReconstructionDiscovery provider_{};
    ReconstructionExtensions global_, adapter_;

    static bool complete(ReconstructionInventory inv, ReconstructionHostExtensions stock) noexcept {
        if (inv.result != VK_SUCCESS || inv.count > 4096 || stock.count > 4096 ||
            (inv.count && !inv.available) || (stock.count && !stock.names)) return false;
        for (std::uint32_t i = 0; i < inv.count; ++i)
            if (!ReconstructionExtensionSink::valid(inv.available[i].extensionName)) return false;
        for (std::uint32_t i = 0; i < stock.count; ++i)
            if (!ReconstructionExtensionSink::valid(stock.names[i])) return false;
        return true;
    }

    template<class Callback>
    static Status collect(ReconstructionExtensions &result, ReconstructionInventory inv,
                          ReconstructionHostExtensions stock, Callback discover) noexcept {
        const auto saved = result.size_;
        ReconstructionExtensionSink sink(result, inv, stock);
        const bool ok = discover(sink);
        if (ok && sink.state_ == Status::requested) return Status::requested;
        result.size_ = saved;
        return sink.state_ == Status::requested ? Status::discovery : sink.state_;
    }

public:
    void reset() noexcept {
        provider_ = {};
        global_.invalidate();
        adapter_.invalidate();
    }

    const ReconstructionExtensions &instance(ReconstructionDiscovery discovery,
            ReconstructionInventory inv, ReconstructionHostExtensions stock = {}) noexcept {
        reset();
        if (!complete(inv, stock)) {
            global_.sr = global_.rr = Status::inventory;
            return global_;
        }
        if (!discovery.instance) return global_;
        provider_ = discovery;
        auto query = [&](dlss::Pass pass) {
            return collect(global_, inv, stock, [&](auto &sink) {
                return discovery.instance(discovery.context, pass, sink);
            });
        };
        global_.sr = query(dlss::Pass::sr);
        global_.rr = query(dlss::Pass::rr);
        return global_;
    }

    const ReconstructionExtensions &device(VkPhysicalDevice gpu, ReconstructionInventory inv,
            ReconstructionHostExtensions stock = {}) noexcept {
        adapter_.invalidate();
        const bool usable = complete(inv, stock);
        auto query = [&](dlss::Pass pass, Status prior) {
            if (prior != Status::requested || !gpu) return Status::prerequisite;
            if (!usable) return Status::inventory;
            if (!provider_.device) return Status::unavailable;
            return collect(adapter_, inv, stock, [&](auto &sink) {
                return provider_.device(provider_.context, pass, gpu, sink);
            });
        };
        adapter_.sr = query(dlss::Pass::sr, global_.sr);
        adapter_.rr = query(dlss::Pass::rr, global_.rr);
        return adapter_;
    }
};

} // namespace qr::render
