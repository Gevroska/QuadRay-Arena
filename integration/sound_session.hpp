// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "sound_output.hpp"
#include "desktop_inputs.hpp"
#include <charconv>
#include <memory>
#include <string>
#include <vector>

namespace desktop {

// Audio v1. The desktop owner thread alone may enumerate or play a cue.
// Device labels live in memory only. Match workers receive a private copy
// of one validated label and never touch the menu's SDL instance.
class SoundSession {
    HMODULE library = nullptr;
    std::unique_ptr<qr::SoundOutput> output;

    qr::SoundOutput &open(const std::filesystem::path &root) {
        if (!library) {
            const auto path = root / L"runtime" / L"free" / L"SDL2.dll";
            qr::verify_file(path, sound_hash);
            library = LoadLibraryExW(path.c_str(), nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
            if (!library) throw qr::Fault("SOUND_DRIVER");
        }
        if (!output) output = std::make_unique<qr::SoundOutput>(library);
        return *output;
    }

    static std::string key(std::string name) {
        qr::input_detail::Sha256 sha;
        qr::input_detail::start_hash(sha);
        if (BCryptHashData(sha.hash, reinterpret_cast<PUCHAR>(name.data()),
                           static_cast<ULONG>(name.size()), 0) < 0)
            throw qr::Fault("SOUND_DRIVER");
        return qr::input_detail::finish_hash(sha);
    }

    std::string resolve(const std::filesystem::path &root, const std::string &wanted) {
        if (wanted == "-") return {};
        if (wanted.size() == 64) {
            for (const auto &name : open(root).devices())
                if (key(name) == wanted) return name;
        }
        throw qr::Fault("SOUND_DEVICE");
    }

public:
    std::string selected;

    void close() noexcept {
        output.reset();
    }

    // Explicit teardown runs before Godot unloads the extension.
    void finish() noexcept {
        close();
        if (library) FreeLibrary(library);
        library = nullptr;
    }

    std::string command(const std::filesystem::path &root, const std::string &request) {
        try {
            if (request == "SOUND_POLL") {
                if (output && output->playing()) return "PLAYING";
                close();
                return "IDLE";
            }
            close();
            if (request == "SOUND_STOP") return "IDLE";
            if (request == "SOUND_LIST") {
                std::string result = "DEVICES";
                for (const auto &name : open(root).devices()) {
                    result += "\n" + key(name) + " " + name;
                }
                close();
                return result;
            }
            if (request.compare(0, 13, "SOUND_OUTPUT ") == 0) {
                selected.clear();
                selected = resolve(root, request.substr(13));
                close();
                return "READY";
            }
            if (request.compare(0, 11, "SOUND_TEST ") == 0) {
                const auto split = request.find(' ', 11);
                if (split == std::string::npos) return "SOUND_INVALID";
                int level = 0;
                const auto end = request.data() + split;
                const auto parsed = std::from_chars(request.data() + 11, end, level);
                if (parsed.ec != std::errc{} || parsed.ptr != end || level < 1 || level > 100)
                    return "SOUND_INVALID";
                auto value = resolve(root, request.substr(split + 1));
                open(root).test(value, level);
                return "PLAYING";
            }
            return "SOUND_INVALID";
        } catch (...) {
            close();
            return "SOUND_DEVICE";
        }
    }
};

inline SoundSession sound;
} // namespace desktop
