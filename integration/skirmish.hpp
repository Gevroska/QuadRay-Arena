// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "catalog.hpp"
#include <charconv>
#include <stdexcept>
#include <string_view>
#include <vector>

namespace qr {

struct BotSlot {
    int index, skill, team;
};

struct Skirmish {
    int arena, rule, frags, minutes, captures, warmup, friendly, team, open;
    std::vector<BotSlot> bots;
};

// Any thread may parse a stable roster and request. The result owns its slots,
// but indices refer only to this roster. Invalid input never appears in errors.
inline Skirmish skirmish(const Roster &roster, std::string_view request) {
    const auto require = [](bool valid) {
        if (!valid) throw std::invalid_argument("SKIRMISH_INVALID");
    };
    // The host limits the complete control message to 4096 bytes.
    require(!request.empty() && request.size() <= 4096 - std::string_view("MATCH ").size());
    const char *cursor = request.data();
    const char *end = cursor + request.size();
    const auto number = [&](unsigned maximum) {
        if (cursor != request.data()) {
            require(cursor != end && *cursor == ' ');
            ++cursor;
        }
        unsigned value = 0;
        const auto parsed = std::from_chars(cursor, end, value, 10);
        require(parsed.ec == std::errc{} && value <= maximum);
        cursor = parsed.ptr;
        return static_cast<int>(value);
    };

    constexpr unsigned last_index = 1023; // Catalogs contain at most 1024 records per kind.
    Skirmish match{};
    match.arena = number(last_index);
    require(static_cast<std::size_t>(match.arena) < roster.arenas.size());
    match.rule = number(4);
    constexpr unsigned modes[] = {1, 2, 0, 4, 8};
    require((roster.arenas[match.arena].modes & modes[match.rule]) != 0);
    const bool teams = match.rule == 3 || match.rule == 4;
    match.frags = number(match.rule == 4 ? 0 : 999);
    match.minutes = number(999);
    match.captures = number(match.rule == 4 ? 99 : 0);
    require(match.frags || match.minutes || match.captures);
    match.warmup = number(120); // Seconds.
    require(!match.warmup || match.warmup >= 5);
    match.friendly = number(teams ? 1 : 0);
    const auto team = [&]() {
        const int side = number(teams ? 2 : 0);
        require(!teams || side != 0);
        return side;
    };
    match.team = team();
    match.open = number(10);
    const int count = number(11);
    require(count >= 1 && count + match.open <= 11);
    match.bots.reserve(count);
    bool opponent = false;
    for (int i = 0; i < count; ++i) {
        const BotSlot bot{number(last_index), number(5), team()};
        require(static_cast<std::size_t>(bot.index) < roster.bots.size() && bot.skill >= 1);
        if (!teams || bot.team != match.team) opponent = true;
        match.bots.push_back(bot);
    }
    require(opponent && cursor == end);
    return match;
}
} // namespace qr
