// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "peer.hpp"
#include "runtime_check.hpp"

namespace qr::peer {
namespace content {
using input_detail::Path;
using input_detail::pk3::MemberDigests;

inline Digest bytes(const std::string &text) {
    if (text.size() != 64) throw Fault("HASH_FAILED");
    auto digit = [](char c) -> unsigned {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        throw Fault("HASH_FAILED");
    };
    Digest out{};
    for (size_t i = 0; i < out.size(); ++i)
        out[i] = static_cast<std::uint8_t>(digit(text[2*i]) * 16 + digit(text[2*i+1]));
    return out;
}

inline Digest group(std::string material) {
    input_detail::Sha256 sha;
    input_detail::start_hash(sha);
    if (BCryptHashData(sha.hash, reinterpret_cast<PUCHAR>(material.data()),
                       static_cast<ULONG>(material.size()), 0) < 0) throw Fault("HASH_FAILED");
    return bytes(input_detail::finish_hash(sha));
}

// Each package is held read-shared across pin verification and member reads.
// Only virtual names chosen by the local caller enter this lookup.
inline void scan(const Path &path, const std::string &expected, input_detail::pk3::Selection &limits,
                 MemberDigests &selected) {
    check_cancel();
    safe_root(path.parent_path());
    input_detail::Reader reader(path);
    verify_file(path, expected);
    auto candidates = selected;
    input_detail::pk3::validate(reader, limits, nullptr, false, nullptr, nullptr, &candidates);
    for (size_t i = 0; i < selected.size(); ++i)
        if (selected[i].second.empty()) selected[i].second.swap(candidates[i].second);
}

// Only consume the canonical record just returned by inputs(), never a peer.
inline std::vector<std::string> package_hashes(const std::vector<Path> &paths, const std::string &record) {
    const auto first = record.find('\n');
    if (first == std::string::npos) throw Fault("INPUT_RECORD");
    auto pos = record.find('\n', first + 1);
    if (pos == std::string::npos) throw Fault("INPUT_RECORD");
    ++pos;
    std::vector<std::string> hashes;
    for (const auto &path : paths) {
        const auto suffix = " " + input_detail::utf8(path.filename()) + "\n";
        if (pos + 64 > record.size() || record.compare(pos + 64, suffix.size(), suffix))
            throw Fault("INPUT_RECORD");
        hashes.push_back(record.substr(pos, 64));
        pos += 64 + suffix.size();
    }
    if (pos != record.size()) throw Fault("INPUT_RECORD");
    return hashes;
}

inline std::string pair(const MemberDigests &members, size_t index, const char *fault) {
    const auto &a = members.at(index).second;
    const auto &b = members.at(index + 1).second;
    if (a.empty() || b.empty()) throw Fault(fault);
    return a + "\n" + b + "\n";
}
} // namespace content

// Blocking local check. The worker borrows stable paths and the embedded
// manifest hashes, returns an owned identity or throws Fault. It writes no
// pins and does not create a session. Recheck before any actual join or host.
inline Identity local_identity(const input_detail::Path &install, const char *const *expected,
        const input_detail::Path &state, int mode, int rule, std::string map,
        const input_detail::Path &folder = {}, const std::string &selection = {}) {
    namespace pk = input_detail::pk3;
    using content::scan;
    check_cancel();
    if (mode < 1 || mode > 3 || (rule != 0 && rule != 1 && rule != 3 && rule != 4) ||
        !catalog_detail::skirmish_map(map)) throw Fault("LAN_INVALID");
    map = catalog_detail::lower(map);
    if ((mode == 2 && (map != "relay" || !folder.empty() || !selection.empty())) ||
        (mode == 3 && map != "campgrounds")) throw Fault("LAN_INVALID");
    safe_root(state);
    const auto runtime = desktop::check_runtime(install, mode, expected, true);
    pk::MemberDigests modules{{"vm/qagame.qvm", {}}, {"vm/cgame.qvm", {}}};
    pk::MemberDigests arena{{"maps/" + map + ".bsp", {}}, {"maps/" + map + ".aas", {}}};
    pk::Selection limits{mode == 3};
    if (mode == 1 || mode == 2) modules.insert(modules.end(), arena.begin(), arena.end());
    if (mode != 1) {
        const auto source = install / L"runtime" / (mode == 2 ? L"free" : L"live");
        pk::Selection support{false};
        scan(source / L"support.pk3", runtime.at(3), support, modules);
    }
    if (mode != 2) {
        std::string pending, verified;
        const auto files = inputs(state, mode, folder, &pending, &verified);
        if (!selection.empty() && selection != verified) throw Fault("INPUT_CHANGED");
        const auto pins = content::package_hashes(files, verified);
        // Package order matches the catalog. Later packages have priority.
        for (size_t i = files.size(); i > 0; --i)
            scan(files[i - 1], pins[i - 1], limits, mode == 1 ? modules : arena);
    }
    const auto module_hash = content::group("QR_MODULES_1\n" + content::pair(modules, 0, "LAN_MODULES"));
    const auto arena_hash = content::group("QR_ARENA_1\n" + map + "\n" +
        (mode == 3 ? content::pair(arena, 0, "LAN_ARENA") : content::pair(modules, 2, "LAN_ARENA")));
    check_cancel();
    // Protocol in the pinned native client. UI, driver, renderer, texture
    // packs, local settings and installation paths never enter the digest.
    return {static_cast<std::uint8_t>(mode), static_cast<std::uint8_t>(rule), 71,
            content::bytes(runtime.at(0)), module_hash, arena_hash};
}
} // namespace qr::peer
