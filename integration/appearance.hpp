// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <algorithm>
#include <cstddef>
#include <map>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace qr {

// One Classic scan per instance. The worker visits packages in descending
// precedence, discards the whole catalog on failure and calls finish before
// transferring ownership. Virtual member names never become disk paths.
class AppearanceCatalog {
    using View = std::string_view;
    enum Part : unsigned {
        lower = 1, upper = 2, head = 4, animation = 8, tga = 16, jpg = 32
    };
    static constexpr unsigned skin_parts = lower | upper | head;
    static constexpr unsigned model_parts = skin_parts | animation;
    static constexpr size_t max_records = 4096;
    static constexpr size_t max_icon = 512 * 1024;
    static constexpr size_t budget = 8 * 1024 * 1024;

    struct Record {
        unsigned seen = 0, current = 0, present = 0;
        std::string targa, jpeg;
    };
    // A bare model key tracks its shared body. A model/skin key tracks
    // the three matching skin files and both optional portrait formats.
    std::map<std::string, Record> records;
    std::vector<std::string> portraits;
    size_t reserved = 0;

    static bool component(View value) {
        return !value.empty() && std::all_of(value.begin(), value.end(), [](char c) {
            return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-';
        });
    }

    std::string *track(const std::string &key, Part part, size_t length) {
        // Once full, keep checking duplicates for retained records. Never
        // evict a shadowing member to make room for a lower package.
        if (records.size() >= max_records && !records.count(key)) return nullptr;
        auto &record = records[key];
        if (record.seen & part) {
            if (record.current & part) record.present &= ~part;
            return nullptr;
        }
        record.seen |= part;
        record.current |= part;
        if (!length) return nullptr;
        if (part != tga && part != jpg) {
            record.present |= part;
            return nullptr;
        }
        if (length > max_icon || length > budget - reserved) return nullptr;
        reserved += length;
        record.present |= part;
        auto &bytes = part == tga ? record.targa : record.jpeg;
        bytes.reserve(length);
        return &bytes;
    }

public:
    std::vector<std::string> choices;

    static bool valid(View value) {
        const auto slash = value.find('/');
        return value.size() <= 48 && slash != View::npos &&
               component(value.substr(0, slash)) && component(value.substr(slash + 1));
    }

    void begin_package() {
        for (auto &item : records) item.second.current = 0;
    }

    // Only the PK3 verifier writes to this destination. Map insertion
    // preserves its address through the package's complete validation.
    std::string *include(View name, size_t length) {
        constexpr View root = "models/players/";
        if (name.size() <= root.size() || name.size() > 80) return nullptr;
        char folded[80];
        for (size_t i = 0; i < name.size(); ++i) {
            char c = name[i];
            if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
            folded[i] = c == '\\' ? '/' : c;
        }
        View path(folded, name.size());
        if (path.substr(0, root.size()) != root) return nullptr;
        path.remove_prefix(root.size());
        const auto slash = path.find('/');
        if (slash == View::npos || slash > 46 || !component(path.substr(0, slash))) return nullptr;
        const std::string model(path.substr(0, slash));
        const auto file = path.substr(slash + 1);
        if (file == "lower.md3") return track(model, lower, length);
        if (file == "upper.md3") return track(model, upper, length);
        if (file == "head.md3") return track(model, head, length);
        if (file == "animation.cfg") return track(model, animation, length);

        const auto underscore = file.find('_'), dot = file.rfind('.');
        if (underscore == View::npos || dot == View::npos || dot <= underscore + 1) return nullptr;
        const auto stem = file.substr(0, underscore), extension = file.substr(dot);
        Part part;
        if (stem == "icon" && extension == ".tga") part = tga;
        else if (stem == "icon" && extension == ".jpg") part = jpg;
        else if (stem == "lower" && extension == ".skin") part = lower;
        else if (stem == "upper" && extension == ".skin") part = upper;
        else if (stem == "head" && extension == ".skin") part = head;
        else return nullptr;
        const auto key = model + "/" + std::string(file.substr(underscore + 1, dot - underscore - 1));
        return valid(key) ? track(key, part, length) : nullptr;
    }

    // File presence only. The engine remains responsible for model loading.
    void finish() {
        for (auto &[key, skin] : records) {
            const auto slash = key.find('/');
            if (slash == std::string::npos || (skin.present & skin_parts) != skin_parts) continue;
            const auto model = records.find(key.substr(0, slash));
            if (model == records.end() || model->second.present != model_parts) continue;
            choices.push_back(key);
            if (skin.present & tga) portraits.push_back(std::move(skin.targa));
            else if (skin.present & jpg) portraits.push_back(std::move(skin.jpeg));
            else portraits.emplace_back();
            if (choices.size() == 256) break;
        }
        records.clear();
    }

    // The returned bytes belong to this completed catalog until moved or destroyed.
    const std::string *portrait(size_t index) const {
        return index < portraits.size() && !portraits[index].empty() ? &portraits[index] : nullptr;
    }
};

} // namespace qr
