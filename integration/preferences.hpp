// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <charconv>
#include <limits>
#include <stdexcept>
#include <string>
#include <string_view>

namespace qr {

// Setup v1, v2 HUD, or v3 HUD and zoom. Any thread may borrow a stable
// request for this call. The caller owns the result and appends it after
// the defaults in a fresh match config.
// Malformed requests fail as a whole without disclosing any input.
inline std::string preference_config(std::string_view request) {
    const auto require = [](bool valid) {
        if (!valid) throw std::invalid_argument("SETUP_INVALID");
    };
    require(!request.empty() && request.size() <= 128);
    const char *cursor = request.data();
    const char *end = cursor + request.size();
    const auto number = [&](unsigned low, unsigned high) {
        if (cursor != request.data()) {
            require(cursor != end && *cursor == ' ');
            ++cursor;
        }
        unsigned value = 0;
        const auto parsed = std::from_chars(cursor, end, value, 10);
        require(parsed.ec == std::errc{} && low <= value && value <= high);
        cursor = parsed.ptr;
        return value;
    };

    std::string config;
    const auto set = [&](const char *name, unsigned value, unsigned places = 0) {
        char digits[std::numeric_limits<unsigned>::digits10 + 1];
        const auto result = std::to_chars(digits, digits + sizeof digits, value);
        std::string text(digits, result.ptr);
        if (places) {
            if (text.size() <= places) text.insert(0, places + 1 - text.size(), '0');
            text.insert(text.size() - places, 1, '.');
        }
        config += "set ";
        config += name;
        config += ' ';
        config += text;
        config += '\n';
    };

    set("sensitivity", number(1, 300), 1);
    config += number(0, 1) ? "set m_pitch -0.022\n" : "set m_pitch 0.022\n";
    set("cg_fov", number(75, 130));
    set("cg_zoomFov", number(100, 750), 1);
    set("cg_autoswitch", number(0, 1));
    set("cg_drawGun", number(0, 1));
    set("cg_simpleItems", number(0, 1));
    const bool crosshair = number(0, 1) != 0;
    if (!crosshair) set("cg_drawCrosshair", 0);
    set("cg_crosshairSize", number(8, 64));
    if (number(0, 1)) {
        set("cg_bobpitch", 0);
        set("cg_bobroll", 0);
    }
    set("cg_marks", number(0, 1));
    set("cg_drawFPS", number(0, 1));
    set("s_volume", number(0, 100), 2);
    if (cursor == end) return config;

    require(end - cursor >= 2 && cursor[0] == ' ' && (cursor[1] == '2' || cursor[1] == '3'));
    const bool zoom = cursor[1] == '3';
    cursor += 2;
    const unsigned style = number(0, 10);
    if (crosshair && style) set("cg_drawCrosshair", style); // Zero keeps the profile style.
    set("cg_crosshairHealth", number(0, 1));
    set("cg_drawCrosshairNames", number(0, 1));
    set("cg_drawTimer", number(0, 1));
    set("cg_drawRewards", number(0, 1));
    set("cg_drawAttacker", number(0, 1));
    set("cg_drawAmmoWarning", number(0, 1));
    set("cg_drawTeamOverlay", number(0, 3));
    set("cg_drawFriend", number(0, 1));
    set("cg_lagometer", number(0, 1));
    if (number(0, 1)) {
        set("com_blood", 0);
        set("cg_gibs", 0);
    }
    if (number(0, 1)) set("cg_brassTime", 0);
    set("color1", number(1, 7));
    set("color2", number(1, 7));
    if (zoom) set("qr_zoomSensitivity", number(10, 300));
    require(cursor == end);
    return config;
}

} // namespace qr
