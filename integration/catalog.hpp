// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <algorithm>
#include <map>
#include <set>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace qr {

struct Stage {
    std::string map, title; // The title is display text only.
    std::vector<std::string> opponents;
    int fraglimit = 0, timelimit = 0; // Time in minutes.
};

namespace catalog_detail {
using View = std::string_view;
using Fields = std::map<std::string, View>;

inline void require(bool valid) {
    if (!valid) throw std::invalid_argument("CATALOG_INVALID");
}

inline std::string lower(View value) {
    std::string result(value);
    for (char &c : result)
        if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    return result;
}

inline bool identifier(View value) {
    return !value.empty() && value.size() <= 48 && std::all_of(value.begin(), value.end(), [](char c) {
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
    });
}

// Each file is a separate lexical unit. Views expire with the caller's text.
struct Reader {
    View rest;

    void skip() {
        for (;;) {
            const auto start = rest.find_first_not_of(" \t\r\n");
            if (start == View::npos) {
                rest = {};
                return;
            }
            rest.remove_prefix(start);
            if (rest.substr(0, 2) == "//") {
                const auto end = rest.find_first_of("\r\n");
                rest.remove_prefix(end == View::npos ? rest.size() : end);
            } else if (rest.substr(0, 2) == "/*") {
                const auto end = rest.find("*/", 2);
                require(end != View::npos);
                rest.remove_prefix(end + 2);
            } else return;
        }
    }

    bool take(char c) {
        skip();
        if (rest.empty() || rest.front() != c) return false;
        rest.remove_prefix(1);
        return true;
    }

    View word() {
        if (take('"')) {
            const auto end = rest.find_first_of("\"\r\n");
            require(end <= 1024 && rest[end] == '"');
            const auto value = rest.substr(0, end);
            rest.remove_prefix(end + 1);
            return value;
        }
        auto end = rest.find_first_of(" \t\r\n{}\"");
        if (end == View::npos) end = rest.size();
        require(end && end <= 1024);
        const auto value = rest.substr(0, end);
        rest.remove_prefix(end);
        return value;
    }

    Fields record() {
        Fields fields;
        while (!take('}')) {
            const auto key = word();
            require(identifier(key) && fields.size() < 64);
            require(fields.emplace(lower(key), word()).second);
        }
        require(!fields.empty());
        return fields;
    }
};

inline std::vector<std::string> words(View text) {
    std::vector<std::string> result;
    for (;;) {
        const auto pos = text.find_first_not_of(" \t");
        if (pos == View::npos) return result;
        text.remove_prefix(pos);
        result.emplace_back(text.substr(0, text.find_first_of(" \t")));
        text.remove_prefix(result.back().size());
    }
}

inline int limit(const Fields &fields, const char *key) {
    const auto item = fields.find(key);
    if (item == fields.end()) return 0;
    require(!item->second.empty());
    int result = 0;
    for (char c : item->second) {
        require(c >= '0' && c <= '9');
        result = result * 10 + (c - '0');
        require(result <= 9999);
    }
    return result;
}
} // namespace catalog_detail

// Thread-independent. The caller resolves virtual files in effective encounter
// order and keeps them stable until return. Stages own all of their data.
// Malformed or incomplete catalogs throw invalid_argument without input details.
inline std::vector<Stage> catalog(const std::vector<std::string> &texts) {
    using namespace catalog_detail;
    require(texts.size() <= 256);
    std::vector<Stage> stages(26);
    std::set<std::string> maps;
    std::size_t next = 1, bytes = 0, records = 0;
    for (const auto &text : texts) {
        require(text.size() <= 1024 * 1024);
        bytes += text.size();
        require(bytes <= 4 * 1024 * 1024);
        for (unsigned char c : text)
            require((c >= 32 && c != 127) || c == '\r' || c == '\n' || c == '\t');
        Reader reader{text};
        while (reader.take('{')) {
            require(++records <= 1024);
            auto fields = reader.record();
            const auto types = words(lower(fields["type"]));
            if (std::find(types.begin(), types.end(), "single") == types.end()) continue;

            const auto special = lower(fields["special"]);
            std::size_t index;
            if (special == "training") index = 0;
            else if (special == "final") index = 25;
            else {
                require(special.empty() && next < 25);
                index = next++;
            }
            auto &stage = stages[index];
            require(stage.map.empty() && identifier(fields["map"]));
            stage.map = fields["map"];
            require(maps.insert(lower(stage.map)).second);
            stage.title = fields["longname"];
            if (stage.title.empty()) stage.title = stage.map;
            require(stage.title.size() <= 128);
            for (unsigned char c : stage.title)
                require(c >= 32 && c < 127 && c != ';' && c != '\\' && c != '+');
            stage.opponents = words(fields["bots"]);
            require(!stage.opponents.empty() && stage.opponents.size() <= 7);
            for (const auto &bot : stage.opponents) require(identifier(bot));
            stage.fraglimit = limit(fields, "fraglimit");
            stage.timelimit = limit(fields, "timelimit");
            if (!stage.fraglimit && !stage.timelimit) stage.fraglimit = 10;
        }
        require(reader.rest.empty());
    }
    require(next == 25 && !stages.front().map.empty() && !stages.back().map.empty());
    return stages;
}
} // namespace qr
