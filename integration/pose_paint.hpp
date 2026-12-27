// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <algorithm>
#include <cstddef>
#include <functional>
#include <initializer_list>
#include <map>
#include <string>
#include <string_view>
#include <vector>

namespace qr {

// Menu-only texture candidates. One catalog worker supplies complete scripts
// and finishes all includes before reading. No views into script bytes escape.
class PosePaint {
    using View = std::string_view;
    using Paths = std::vector<std::string>;
    static constexpr View root = "models/players/";
    static constexpr size_t max_path = 80, max_model = 46, max_records = 4096;
    struct Record {
        Paths paths;
        bool complete = false, hidden = false;
    };
    std::map<std::string, Record, std::less<>> records;

    static bool component(View word) {
        return !word.empty() && std::all_of(word.begin(), word.end(), [](char c) {
            return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_';
        });
    }

    static bool shader(View name) {
        if (name.substr(0, root.size()) != root) return false;
        name.remove_prefix(root.size());
        const auto slash = name.find('/');
        return slash <= max_model && component(name.substr(0, slash)) && component(name.substr(slash + 1));
    }

    static bool texture(View path, View directory) {
        for (View prefix : {directory, View("textures/effects/"), View("textures/sfx/")}) {
            if (path.substr(0, prefix.size()) != prefix) continue;
            path.remove_prefix(prefix.size());
            const auto dot = path.find('.');
            return component(path.substr(0, dot)) &&
                   (dot == View::npos || path.substr(dot) == ".tga" || path.substr(dot) == ".jpg");
        }
        return false;
    }

    enum class Kind { word, open, close, end };
    struct Lexer {
        View rest;
        bool newline = false;

        static bool delimiter(char c) {
            return c == '{' || c == '}' || c == ' ' || (c >= '\t' && c <= '\r');
        }

        Kind next(std::string &word) {
            newline = false;
            while (!rest.empty()) {
                const char first = rest.front();
                if (first == '{' || first == '}') {
                    rest.remove_prefix(1);
                    return first == '{' ? Kind::open : Kind::close;
                }
                if (delimiter(first)) {
                    if (first == '\n' || first == '\r') newline = true;
                    rest.remove_prefix(1);
                } else if (rest.substr(0, 2) == "//") {
                    const auto end = rest.find_first_of("\r\n");
                    if (end == View::npos) return Kind::end;
                    rest.remove_prefix(end);
                } else if (rest.substr(0, 2) == "/*") {
                    const auto end = rest.find("*/", 2);
                    if (end == View::npos) return Kind::end;
                    if (rest.substr(0, end).find_first_of("\r\n") != View::npos) newline = true;
                    rest.remove_prefix(end + 2);
                } else {
                    break;
                }
            }
            if (rest.empty()) return Kind::end;
            View token;
            if (rest.front() == '"') {
                rest.remove_prefix(1);
                const auto end = rest.find_first_of("\"\r\n");
                if (end == View::npos || rest[end] != '"') return Kind::end;
                token = rest.substr(0, end);
                rest.remove_prefix(end + 1);
                if (!rest.empty() && !delimiter(rest.front()) &&
                    rest.substr(0, 2) != "//" && rest.substr(0, 2) != "/*") return Kind::end;
            } else {
                size_t length = 0;
                // Keep doubled slashes inside unquoted words so malformed
                // paths cannot turn into valid basenames by truncation.
                while (length < rest.size() && !delimiter(rest[length])) {
                    if (rest[length] == '/' && rest.substr(length, 2) == "/*") break;
                    if (rest[length] == '"') return Kind::end;
                    ++length;
                }
                token = rest.substr(0, length);
                rest.remove_prefix(length);
            }
            // Consume overlong words in full, never use a truncated prefix.
            word.clear();
            if (token.size() <= max_path) {
                for (char c : token) word += c >= 'A' && c <= 'Z' ? char(c + 'a' - 'A') : c;
            }
            return Kind::word;
        }
    };

public:
    void include(View text) {
        Lexer lexer{text};
        std::string word, name;
        size_t depth = 0;
        Record *active = nullptr;
        View directory;
        enum class Stage { directive, argument, skip };
        auto stage = Stage::skip;
        for (;;) {
            const auto kind = lexer.next(word);
            if (kind == Kind::end) return;
            if (kind == Kind::open) {
                if (++depth == 1 && shader(name)) {
                    // Keep even unfinished or ambiguous records as tombstones.
                    // Check duplicates after saturation without evicting names.
                    const auto found = records.find(name);
                    if (found != records.end()) {
                        found->second = {};
                    } else if (records.size() < max_records) {
                        active = &records[name];
                        directory = View(name).substr(0, name.rfind('/') + 1);
                    }
                }
                stage = depth <= 2 ? Stage::directive : Stage::skip;
            } else if (kind == Kind::close) {
                if (!depth) return;
                if (--depth == 0) {
                    if (active) active->complete = true;
                    active = nullptr;
                    name.clear();
                }
                stage = Stage::skip;
            } else if (!depth) {
                name = word;
            } else if (depth == 1 && active) {
                if (lexer.newline) stage = Stage::directive;
                if (stage == Stage::argument) {
                    if (word == "nodraw") active->hidden = true;
                    stage = Stage::skip;
                } else if (stage == Stage::directive) {
                    stage = word == "surfaceparm" ? Stage::argument : Stage::skip;
                }
            } else if (depth == 2 && active && active->paths.size() < 8) {
                // Only direct stages contribute. Skip the rest of unrecognized
                // directive lines so their arguments cannot masquerade as maps.
                if (lexer.newline) stage = Stage::directive;
                if (stage == Stage::argument) {
                    if (texture(word, directory)) active->paths.push_back(word);
                    stage = Stage::directive;
                } else if (stage == Stage::directive) {
                    stage = word == "map" || word == "clampmap" ? Stage::argument : Stage::skip;
                }
            }
        }
    }

    // Lowercase, extensionless keys. Returned vectors belong to the finished
    // catalog and remain valid until it is moved, modified or destroyed.
    const Paths *find(View name) const {
        if (name.size() > max_path) return nullptr;
        const auto it = records.find(name);
        return it != records.end() && it->second.complete ? &it->second.paths : nullptr;
    }

    bool hidden(View name) const {
        const auto it = records.find(name);
        return it != records.end() && it->second.complete && it->second.hidden;
    }

    Paths stems(View model) const {
        Paths result;
        if (model.size() > max_model || !component(model)) return result;
        const auto prefix = std::string(root) + std::string(model) + "/";
        for (auto it = records.lower_bound(prefix); it != records.end(); ++it) {
            if (it->first.compare(0, prefix.size(), prefix) != 0) break;
            if (it->second.complete) result.push_back(it->first.substr(prefix.size()));
        }
        return result;
    }
};

} // namespace qr
