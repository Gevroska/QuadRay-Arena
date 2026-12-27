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

struct Arena {
    std::string map, title; // Only the map identifier is a command token.
    unsigned modes; // FFA (including single) 1, tournament 2, team 4, CTF 8.
};

struct Roster {
    std::vector<Arena> arenas;
    std::vector<std::string> bots;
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

// Only non-campaign maps may join nonempty identifier segments with hyphens.
inline bool skirmish_map(View value) {
    if (value.size() > 48) return false;
    for (;;) {
        const auto dash = value.find('-');
        if (!identifier(value.substr(0, dash))) return false;
        if (dash == View::npos) return true;
        value.remove_prefix(dash + 1);
    }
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

template<class Visit>
inline void each_record(const std::vector<std::string> &texts, Visit visit) {
    require(texts.size() <= 256);
    std::size_t bytes = 0, records = 0;
    for (const auto &text : texts) {
        require(text.size() <= 1024 * 1024);
        bytes += text.size();
        require(bytes <= 4 * 1024 * 1024);
        for (unsigned char c : text)
            require((c >= 32 && c != 127) || c == '\r' || c == '\n' || c == '\t');
        Reader reader{text};
        while (reader.take('{')) {
            require(++records <= 1024);
            visit(reader.record());
        }
        require(reader.rest.empty());
    }
}

inline unsigned modes(const std::vector<std::string> &types) {
    require(!types.empty());
    unsigned mask = 0;
    for (const auto &type : types) {
        require(identifier(type));
        if (type == "ffa" || type == "single") mask |= 1;
        else if (type == "tourney") mask |= 2;
        else if (type == "team") mask |= 4;
        else if (type == "ctf") mask |= 8;
    }
    return mask;
}

// Campaign slots are fixed. The skirmish menu instead groups ordinary singles,
// special singles and other eligible arenas in encounter order within each group.
inline std::vector<Stage> read_arenas(const std::vector<std::string> &texts, Roster *menu) {
    std::vector<Stage> stages(26);
    std::vector<Arena> specials, others;
    std::set<std::string> maps;
    std::size_t next = 1;
    each_record(texts, [&](Fields fields) {
        const auto types = words(lower(fields["type"]));
        const bool single = std::find(types.begin(), types.end(), "single") != types.end();
        if (!menu && !single) return;

        const auto map = fields["map"];
        require(single ? identifier(map) : skirmish_map(map));
        require(maps.insert(lower(map)).second);
        const auto title = fields["longname"].empty() ? map : fields["longname"];
        require(title.size() <= 128);
        for (unsigned char c : title)
            require(c >= 32 && c < 127 && c != ';' && c != '\\' && c != '+');
        const auto special = lower(fields["special"]);
        if (menu) {
            const auto mask = modes(types);
            auto &group = !single ? others : special.empty() ? menu->arenas : specials;
            if (mask) group.push_back({std::string(map), std::string(title), mask});
        }
        if (!single) return;

        std::size_t index;
        if (special == "training") index = 0;
        else if (special == "final") index = 25;
        else {
            require(special.empty() && next < 25);
            index = next++;
        }
        auto &stage = stages[index];
        require(stage.map.empty());
        stage.map = map;
        stage.title = title;
        stage.opponents = words(fields["bots"]);
        require(!stage.opponents.empty() && stage.opponents.size() <= 7);
        for (const auto &bot : stage.opponents) require(identifier(bot));
        stage.fraglimit = limit(fields, "fraglimit");
        stage.timelimit = limit(fields, "timelimit");
        if (!stage.fraglimit && !stage.timelimit) stage.fraglimit = 10;
    });
    require(next == 25 && !stages.front().map.empty() && !stages.back().map.empty());
    if (menu) {
        for (auto &arena : specials) menu->arenas.push_back(std::move(arena));
        for (auto &arena : others) menu->arenas.push_back(std::move(arena));
        require(menu->arenas.size() >= 35);
    }
    return stages;
}
} // namespace catalog_detail

// Both readers are thread-independent. The caller supplies stable virtual files
// in effective encounter order until return. Results own all displayed data.
// Malformed or incomplete catalogs throw invalid_argument without input details.
inline std::vector<Stage> catalog(const std::vector<std::string> &texts) {
    return catalog_detail::read_arenas(texts, nullptr);
}

inline Roster roster(const std::vector<std::string> &arenas, const std::vector<std::string> &bots) {
    using namespace catalog_detail;
    Roster result;
    std::set<std::string> names;
    each_record(bots, [&](Fields fields) {
        const auto name = fields["name"];
        require(identifier(name) && names.insert(lower(name)).second);
        result.bots.emplace_back(name);
    });
    require(result.bots.size() >= 32);
    for (const auto &stage : read_arenas(arenas, &result))
        for (const auto &bot : stage.opponents) require(names.count(lower(bot)) != 0);
    return result;
}
} // namespace qr
