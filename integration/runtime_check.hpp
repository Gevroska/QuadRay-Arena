// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "desktop_inputs.hpp"

namespace desktop {

// Blocking, read-only on any thread. Borrow the install tree and four expected
// manifest hashes (slot zero unused) for this call. Keep the tree stable through
// use. Return owned hashes in bundle order or throw qr::Fault, including CANCELLED.
inline std::vector<std::string> check_runtime(const std::filesystem::path &install, int mode,
                                              const char *const *expected, bool verify_payloads) {
    if (mode < 1 || mode > 3) throw qr::Fault("INPUT_MODE");
    if (!expected || !expected[mode] || !expected[mode][0]) throw qr::Fault("BUILD_VERSION");
    qr::check_cancel();
    const wchar_t *names[] = {L"", L"classic", L"free", L"live"};
    const wchar_t *files[] = {L"ioquake3.exe", L"renderer_opengl1.dll", L"SDL2.dll", L"support.pk3"};
    const auto source = qr::input_detail::checked_dir(install / L"runtime" / names[mode]);
    const auto file = source / L"build.txt";
    // Keep a read-shared handle across authentication and parsing. This permits
    // verify_file's second reader while denying writes and deletion of the leaf.
    qr::input_detail::Reader manifest(file);
    qr::verify_file(file, expected[mode]);

    const std::string header = "QR_DESKTOP_1_" + std::to_string(mode) + "\n";
    const size_t count = mode == 1 ? 3 : 4;
    std::string text(header.size() + count * 65, '\0');
    char extra;
    if (manifest.read(text.data(), static_cast<DWORD>(text.size())) != text.size() ||
        manifest.read(&extra, 1) || text.compare(0, header.size(), header))
        throw qr::Fault("BUILD_VERSION");
    std::vector<std::string> hashes;
    for (size_t pos = header.size(); pos < text.size(); pos += 65) {
        if (text.find_first_not_of("0123456789abcdefABCDEF", pos) != pos + 64 || text[pos + 64] != '\n')
            throw qr::Fault("BUILD_VERSION");
        hashes.push_back(text.substr(pos, 64));
    }
    if (verify_payloads) {
        for (size_t i = 0; i < count; ++i) qr::verify_file(source / files[i], hashes[i]);
    }
    qr::check_cancel();
    return hashes;
}

} // namespace desktop
