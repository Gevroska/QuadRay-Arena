// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "pose_paint.hpp"
#include <algorithm>
#include <array>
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
        size_t body_index = View::npos;
        std::string targa, jpeg;
    };
    // A bare model key tracks its shared body. A model/skin key tracks
    // the three matching skin files and both optional portrait formats.
    std::map<std::string, Record> records;
    std::vector<std::string> portraits;
    size_t reserved = 0;

    // The menu opts in. Count shadowing entries too, so hitting a limit can
    // never expose a lower package's version of the same file.
    static constexpr size_t max_files = 8192;
    static constexpr size_t pose_budget = 160 * 1024 * 1024;
    static constexpr size_t max_model = 8 * 1024 * 1024;
    static constexpr size_t max_texture = 2 * 1024 * 1024;
    static constexpr size_t max_text = 64 * 1024;
    static constexpr size_t max_textures = 128;
    struct Capture {
        size_t package = 0, expected = 0, texture_index = View::npos;
        std::string bytes;
    };
    struct Body {
        std::array<std::string, 4> parts;
        std::string names;
        std::vector<size_t> textures;
    };
    struct Skin {
        size_t body_index;
        std::array<std::string, 3> parts;
    };
    bool capture_pose;
    size_t package = 0, pose_reserved = 0, script_reserved = 0;
    std::vector<std::string> images;
    std::map<std::string, Capture> captures;
    std::vector<Body> bodies;
    std::vector<Skin> skins;

    std::string *capture(const std::string &model, View file, size_t length, size_t limit) {
        const auto key = model + "/" + std::string(file);
        auto found = captures.find(key);
        if (found != captures.end()) {
            // The first destination may still be pending verification.
            if (found->second.package == package) found->second.expected = 0;
            return nullptr;
        }
        if (captures.size() == max_files) return nullptr;
        auto &entry = captures[key];
        entry.package = package;
        if (!length || length > limit || length > pose_budget - pose_reserved) return nullptr;
        pose_reserved += length;
        entry.expected = length;
        entry.bytes.reserve(length);
        return &entry.bytes;
    }

    std::string take(const std::string &key) {
        auto found = captures.find(key);
        if (found == captures.end() || found->second.bytes.size() != found->second.expected) return {};
        return std::move(found->second.bytes);
    }

    // Optional script and shared texture inputs stay in a disjoint namespace.
    // They never become standalone preview entries or executable instructions.
    std::string *auxiliary(View path, size_t length) {
        const auto slash = path.rfind('/'), dot = path.rfind('.');
        if (slash == View::npos || dot == View::npos || dot <= slash + 1 ||
            !component(path.substr(slash + 1, dot - slash - 1))) return nullptr;
        const auto folder = path.substr(0, slash), ext = path.substr(dot);
        if (folder == "scripts" && ext == ".shader") {
            constexpr size_t script_limit = 512 * 1024, script_budget = 4 * 1024 * 1024;
            auto *out = capture("", path, length, std::min(script_limit, script_budget - script_reserved));
            if (out) script_reserved += length;
            return out;
        }
        if ((folder == "textures/effects" || folder == "textures/sfx") && (ext == ".tga" || ext == ".jpg"))
            return capture("", path, length, max_texture);
        return nullptr;
    }

    // Multiple logical materials can select the same verified image. Store
    // each byte buffer once regardless of the number of aliases or skins.
    size_t texture(const std::string &key) {
        auto file = captures.find(key);
        if (file == captures.end()) return View::npos;
        auto &slot = file->second.texture_index;
        if (slot == View::npos) {
            auto bytes = take(key);
            if (bytes.empty()) return View::npos;
            slot = images.size();
            images.push_back(std::move(bytes));
        }
        return slot;
    }

    void add_paint(Body &body, const std::string &model, const PosePaint &paint) {
        const auto root = "models/players/" + model + "/";
        for (const auto &name : paint.stems(model)) {
            if (body.textures.size() == max_textures) break;
            if (name.size() > 63 || !component(name)) continue;
            const auto *maps = paint.find(root + name);
            if (!maps) continue;
            const bool hidden = paint.hidden(root + name);
            // Resolve local layers first so unused shared effects can be released.
            size_t chosen = View::npos;
            for (bool local : {true, false}) {
                if (hidden || chosen != View::npos) break;
                for (const auto &map : *maps) {
                    if ((map.compare(0, root.size(), root) == 0) != local) continue;
                    auto key = local ? model + "/" + map.substr(root.size()) : "/" + map;
                    const auto dot = key.rfind('.');
                    const auto base = key.substr(0, dot);
                    if (dot != std::string::npos) chosen = texture(key);
                    if (chosen == View::npos) chosen = texture(base + ".tga");
                    if (chosen == View::npos) chosen = texture(base + ".jpg");
                    if (chosen != View::npos) break;
                }
            }
            if (!hidden && chosen == View::npos) continue;
            if (!body.names.empty()) body.names += '\n';
            body.names += (hidden ? "!" : "*") + name;
            body.textures.push_back(chosen);
        }
    }

    // Share each body and its texture table across all selected skins.
    // Drop unused captures after finish, including files for incomplete sets.
    void finish_pose(const PosePaint &paint, size_t &body_index, const std::string &model, const std::string &skin) {
        const auto prefix = model + "/";
        if (body_index == View::npos) {
            body_index = bodies.size();
            auto &body = bodies.emplace_back();
            body.parts = {take(prefix + "lower.md3"), take(prefix + "upper.md3"),
                          take(prefix + "head.md3"), take(prefix + "animation.cfg")};
            for (auto file = captures.lower_bound(prefix); file != captures.end(); ++file) {
                if (file->first.compare(0, prefix.size(), prefix) != 0) break;
                const View name = View(file->first).substr(prefix.size());
                const auto ext = name.substr(name.size() - 4);
                if (ext != ".jpg" && ext != ".tga") continue;
                auto id = texture(file->first);
                if (id == View::npos) continue;
                if (!body.names.empty()) body.names += '\n';
                body.names += name;
                body.textures.push_back(id);
                if (body.textures.size() == max_textures) break;
            }
            add_paint(body, model, paint);
        }
        const auto suffix = "_" + skin + ".skin";
        skins.push_back({body_index, {take(prefix + "lower" + suffix), take(prefix + "upper" + suffix),
                                      take(prefix + "head" + suffix)}});
    }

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

    AppearanceCatalog(bool with_pose = false) : capture_pose(with_pose) {}

    static bool valid(View value) {
        const auto slash = value.find('/');
        return value.size() <= 48 && slash != View::npos &&
               component(value.substr(0, slash)) && component(value.substr(slash + 1));
    }

    void begin_package() {
        ++package;
        for (auto &item : records) item.second.current = 0;
    }

    // Only the PK3 verifier writes to this destination. Map insertion
    // preserves its address through the package's complete validation.
    std::string *include(View name, size_t length) {
        constexpr View root = "models/players/";
        if (name.size() > 80) return nullptr;
        char folded[80];
        for (size_t i = 0; i < name.size(); ++i) {
            char c = name[i];
            if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
            folded[i] = c == '\\' ? '/' : c;
        }
        View path(folded, name.size());
        if (path.substr(0, root.size()) != root)
            return capture_pose ? auxiliary(path, length) : nullptr;
        path.remove_prefix(root.size());
        const auto slash = path.find('/');
        if (slash == View::npos || slash > 46 || !component(path.substr(0, slash))) return nullptr;
        const std::string model(path.substr(0, slash));
        const auto file = path.substr(slash + 1);
        auto body = [&](Part part) -> std::string * {
            track(model, part, length);
            return capture_pose ? capture(model, file, length, part == animation ? max_text : max_model)
                                : nullptr;
        };
        if (file == "lower.md3") return body(lower);
        if (file == "upper.md3") return body(upper);
        if (file == "head.md3") return body(head);
        if (file == "animation.cfg") return body(animation);

        const auto underscore = file.find('_'), dot = file.rfind('.');
        if (dot == View::npos) return nullptr;
        const auto stem = file.substr(0, underscore), extension = file.substr(dot);
        if (capture_pose && (extension == ".jpg" || extension == ".tga") && stem != "icon") {
            const auto basename = file.substr(0, dot);
            if (basename == "icon" || !component(basename)) return nullptr;
            return capture(model, file, length, max_texture);
        }
        if (underscore == View::npos || dot <= underscore + 1) return nullptr;
        Part part;
        if (stem == "icon" && extension == ".tga") part = tga;
        else if (stem == "icon" && extension == ".jpg") part = jpg;
        else if (stem == "lower" && extension == ".skin") part = lower;
        else if (stem == "upper" && extension == ".skin") part = upper;
        else if (stem == "head" && extension == ".skin") part = head;
        else return nullptr;
        const auto key = model + "/" + std::string(file.substr(underscore + 1, dot - underscore - 1));
        if (!valid(key)) return nullptr;
        if (part == tga || part == jpg) return track(key, part, length);
        track(key, part, length);
        return capture_pose ? capture(model, file, length, max_text) : nullptr;
    }

    // Choices depend on file presence only. The engine still loads gameplay models.
    void finish() {
        PosePaint paint;
        for (auto &[key, file] : captures)
            if (key.compare(0, 9, "/scripts/") == 0 && file.expected && file.expected == file.bytes.size())
                paint.include(file.bytes);
        for (auto &[key, skin] : records) {
            const auto slash = key.find('/');
            if (slash == std::string::npos || (skin.present & skin_parts) != skin_parts) continue;
            const auto model = records.find(key.substr(0, slash));
            if (model == records.end() || model->second.present != model_parts) continue;
            choices.push_back(key);
            if (capture_pose) finish_pose(paint, model->second.body_index, model->first, key.substr(slash + 1));
            if (skin.present & tga) portraits.push_back(std::move(skin.targa));
            else if (skin.present & jpg) portraits.push_back(std::move(skin.jpeg));
            else portraits.emplace_back();
            if (choices.size() == 256) break;
        }
        records.clear();
        captures.clear();
    }

    // The returned bytes belong to this completed catalog until moved or destroyed.
    const std::string *portrait(size_t index) const {
        return index < portraits.size() && !portraits[index].empty() ? &portraits[index] : nullptr;
    }

    // Read only after finish on the receiving thread. Lifetime matches portrait.
    // Parts 0..3 are body files, 4..6 the matching skins, 7 the newline-separated
    // texture basenames and 8..135 their bytes. Missing or rejected parts are null.
    const std::string *pose(size_t index, size_t part) const {
        if (index >= skins.size() || part >= 8 + max_textures) return nullptr;
        const auto &skin = skins[index];
        const auto &body = bodies[skin.body_index];
        const std::string *bytes = nullptr;
        if (part < 4) bytes = &body.parts[part];
        else if (part < 7) bytes = &skin.parts[part - 4];
        else if (part == 7) bytes = &body.names;
        else if (part - 8 < body.textures.size() && body.textures[part - 8] != View::npos)
            bytes = &images[body.textures[part - 8]];
        return bytes && !bytes->empty() ? bytes : nullptr;
    }
};

} // namespace qr
