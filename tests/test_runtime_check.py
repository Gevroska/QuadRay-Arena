# SPDX-License-Identifier: GPL-2.0-or-later
"""Read-only desktop runtime checks against synthetic files in the external lab."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import zipfile

from tools import prep


# Compile the production helper in isolation. Redirect all screen APIs to
# synthetic monitors so no test queries or changes an operator display.
DISPLAY_TEST = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#define NOMINMAX
#include <windows.h>
#include <algorithm>
#include <array>
#include <cassert>
#include <charconv>
#include <cstdint>
#include <cwchar>
#include <set>
#include <string>
#include <string_view>

static DEVMODEW mode(DWORD w, DWORD h, DWORD hz, DWORD flags = 0, DWORD orientation = 0) {
    DEVMODEW m{};
    m.dmSize = sizeof(m);
    m.dmPelsWidth = w;
    m.dmPelsHeight = h;
    m.dmDisplayFrequency = hz;
    m.dmBitsPerPel = 32;
    m.dmDisplayFlags = flags;
    m.dmDisplayOrientation = orientation;
    return m;
}
static DEVMODEW live = mode(1920, 1080, 60);
static int writes, tests;
static bool duplicate, clone_panel, replaced, reject, fail_release, wrong_rate, query_failed;
static BOOL monitors(HDC, LPCRECT, MONITORENUMPROC visit, LPARAM data) {
    RECT left{-800, -100, 0, 500}, main{0, 0, LONG(live.dmPelsWidth), LONG(live.dmPelsHeight)};
    if (!visit(HMONITOR(1), nullptr, &left, data) || !visit(HMONITOR(2), nullptr, &main, data)) return FALSE;
    return !duplicate || visit(HMONITOR(3), nullptr, &main, data);
}
static BOOL mock_info(HMONITOR h, MONITORINFO *result) {
    assert(result->cbSize == sizeof(MONITORINFOEXW));
    auto *details = reinterpret_cast<MONITORINFOEXW *>(result);
    std::wcscpy(details->szDevice, h == HMONITOR(2) ? L"main" : L"left");
    return TRUE;
}
static BOOL devices(const wchar_t *, DWORD i, DISPLAY_DEVICEW *panel, DWORD flags) {
    assert(panel->cb == sizeof(*panel) && flags == EDD_GET_DEVICE_INTERFACE_NAME);
    if (i > DWORD(clone_panel)) return FALSE;
    panel->StateFlags = DISPLAY_DEVICE_ACTIVE;
    std::wcscpy(panel->DeviceID, replaced ? L"changed" : L"panel");
    return TRUE;
}
static BOOL settings(const wchar_t *name, DWORD index, DEVMODEW *result) {
    assert(result->dmSize == sizeof(*result));
    if (query_failed) return FALSE;
    const DEVMODEW choices[]{mode(1920,1080,60), mode(1280,720,120), mode(1280,720,120),
        mode(1280,720,60), mode(1920,1080,144,DM_INTERLACED), mode(800,600,60),
        mode(1920,1080,1), mode(1920,1080,75,0,1)};
    if (index == ENUM_CURRENT_SETTINGS) *result = !std::wcscmp(name, L"main") ? live : choices[5];
    else if (index < std::size(choices)) *result = choices[index];
    else return FALSE;
    return TRUE;
}
static LONG change_mode(const wchar_t *name, DEVMODEW *m, HWND window, DWORD flags, void *extra) {
    assert(!std::wcscmp(name, L"main") && !window && !extra);
    assert(m->dmSize == sizeof(*m) && m->dmFields == (DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY));
    assert((flags & ~(CDS_TEST | CDS_FULLSCREEN)) == 0);
    if (flags & CDS_TEST) {
        ++tests;
        return reject ? DISP_CHANGE_BADMODE : DISP_CHANGE_SUCCESSFUL;
    }
    ++writes;
    if (!flags && fail_release) return DISP_CHANGE_FAILED;
    live = mode(m->dmPelsWidth, m->dmPelsHeight, flags && wrong_rate ? 61 : m->dmDisplayFrequency);
    return DISP_CHANGE_SUCCESSFUL;
}
#define EnumDisplayMonitors monitors
#define GetMonitorInfoW mock_info
#define EnumDisplayDevicesW devices
#define EnumDisplaySettingsW settings
#define ChangeDisplaySettingsExW change_mode
// DISPLAY_HELPER
int main() {
    using screen_mode::command;
    const auto *list = "DISPLAY_MODES 800 100 1920 1080";
    const auto *request = "DISPLAY_SET 800 100 1920 1080 1280 720 120";
    assert(command(list) == "MODES 60 800 600 60 1280 720 60 1280 720 120 1920 1080 60");
    assert(command("DISPLAY_MODES 0 0 1920 1080") == "DISPLAY_UNAVAILABLE");
    duplicate = true;
    assert(command(list) == "DISPLAY_UNAVAILABLE");
    duplicate = false;
    clone_panel = true;
    assert(command(request) == "DISPLAY_UNAVAILABLE");
    clone_panel = false;
    for (auto *bad : {"DISPLAY_SET 800 100 1920 1080 1920 1080 144", "DISPLAY_SET 800 100 1920 1080 1280 720 120 ",
                      "DISPLAY_SET 800 100 1920 1080 1280 720", "DISPLAY_SET 800 100 1920 1080 1280 720 4294967416",
                      "DISPLAY_SET 800 100 1920 1080 1920 1080 75", "DISPLAY_SET 800 100 1920 1080 1280 720 -1"})
        assert(command(bad) == "DISPLAY_UNAVAILABLE");
    assert(command("DISPLAY_SET 800 100 1920 1080 1920 1080 60") == "READY");
    assert(!tests && !writes);
    reject = true;
    assert(command(request) == "DISPLAY_UNAVAILABLE" && tests == 1 && !writes);
    reject = false;
    assert(command(request) == "READY" && live.dmDisplayFrequency == 120);
    assert(command(request) == "DISPLAY_UNAVAILABLE");
    assert(command("DISPLAY_SET 0 0 800 600 1280 720 60") == "DISPLAY_UNAVAILABLE");
    assert(command("DISPLAY_SET 800 100 1280 720 1280 720 60") == "READY");
    assert(live.dmDisplayFrequency == 60 && live.dmPelsWidth == 1280);
    fail_release = true;
    assert(command("DISPLAY_RELEASE") == "DISPLAY_RESTORE");
    fail_release = false;
    query_failed = true;
    assert(command("DISPLAY_RELEASE") == "DISPLAY_RESTORE" && writes == 3);
    query_failed = false;
    assert(command("DISPLAY_RELEASE") == "READY" && live.dmPelsWidth == 1920);
    assert(command("DISPLAY_RELEASE") == "READY" && writes == 4);
    wrong_rate = true;
    assert(command(request) == "DISPLAY_UNAVAILABLE" && writes == 6 && live.dmDisplayFrequency == 60);
    wrong_rate = false;
    assert(command(request) == "READY");
    live = mode(800, 600, 60);
    assert(command("DISPLAY_RELEASE") == "READY" && writes == 7);
    live = mode(1920, 1080, 60);
    assert(command(request) == "READY");
    replaced = true;
    assert(command("DISPLAY_RELEASE") == "DISPLAY_RESTORE" && writes == 8);
}
"""


@unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                     "Needs Windows, an external lab and g++")
class DisplayModeTests(unittest.TestCase):
    def test_scoped_exclusive(self):
        source = (Path(__file__).resolve().parents[1] / "integration" / "native.cpp").read_text(encoding="utf-8")
        start = source.index("namespace screen_mode {")
        end = source.index("} // namespace screen_mode", start)
        harness = DISPLAY_TEST.replace("// DISPLAY_HELPER", source[start:end] + "}")
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="modes-") as work:
            folder = Path(work)
            (folder/"modes.cpp").write_text(harness, encoding="ascii", newline="\n")
            env = dict(os.environ, TEMP=work, TMP=work, TMPDIR=work)
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-O2",
                            "modes.cpp", "-o", "modes.exe"], cwd=folder, env=env, check=True, timeout=90)
            subprocess.run([folder/"modes.exe"], cwd=folder, env=env, check=True, timeout=10)



HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "runtime_check.hpp"
#include <iostream>

int main(int argc, char **argv) {
    if (argc != 6) return 1;
    const int mode = std::stoi(argv[1]);
    const std::string action = argv[2];
    const char *expected[] = {"", argv[3], argv[4], argv[5]};
    const std::atomic_bool cancelled{action == "cancel"};
    qr::cancel_flag = &cancelled;
    try {
        const auto hashes = desktop::check_runtime(std::filesystem::current_path(), mode,
                                                   expected, action != "manifest");
        qr::cancel_flag = nullptr;
        for (const auto &hash : hashes) std::cout << hash << '\n';
    } catch (const qr::Fault &error) {
        qr::cancel_flag = nullptr;
        std::cout << error.what();
        return 2;
    }
}
"""

CONTROL = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "native.cpp"
#include <cassert>
#include <iostream>

static std::string command(const std::string &request) {
    try { return session_control(request); }
    catch (const qr::Fault &error) { return error.what(); }
}

static void expect(int line, const std::string &request, const std::string &result,
                   const std::string &pending = "") {
    for (int i = 0; i < 5000; ++i) {
        const auto reply = command(request);
        if (reply == result) return;
        if (pending.empty() || reply != pending) {
            std::cerr << "line " << line << " expected " << result << " got " << reply << '\n';
            std::exit(2);
        }
        Sleep(1);
    }
    std::cerr << "timeout at line " << line << '\n';
    std::exit(3);
}

#define CHECK(...) expect(__LINE__, __VA_ARGS__)

static void ping_check(bool timed) {
    using namespace qr::peer;
    const Identity id{2, 0, 71, {1}, {2}, {3}};
    const auto now = [] {
        using namespace std::chrono;
        return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
    };
    qr::lan::Exchange host;
    unsigned port = 0;
    for (unsigned attempt = 0; attempt < 8; ++attempt) {
        port = 49152 + ((GetCurrentProcessId() + attempt) % 16384);
        if (std::string(host.start(Kind::offer, id, "127.0.0.1", "127.0.0.2", port, now())) == "LAN_WAIT")
            break;
    }
    assert(host.active());
    peer_plan = {Kind::spectate, "127.0.0.2", "127.0.0.1", port};
    desktop::cancelled = false;
    desktop::checking_lan = std::async(std::launch::async, [id] { return id; });
    const auto *poll = timed ? "LAN_STATUS_TIMED" : "LAN_STATUS";
    CHECK(poll, "LAN_WAIT", "CHECKING");
    std::string result;
    for (int i = 0; i < 2000; ++i) {
        result = command(poll);
        if (result != "LAN_WAIT") break;
        assert(std::string(host.poll(now())) == "LAN_WAIT");
        Sleep(1);
    }
    if (timed) {
        assert(result.rfind("LAN_MATCH ", 0) == 0);
        const auto ms = std::stoul(result.substr(10));
        assert(ms < qr::lan::Exchange::no_ping && result == "LAN_MATCH " + std::to_string(ms));
    } else {
        assert(result == "LAN_MATCH");
    }
    CHECK("LAN_STATUS_TIMED", "LAN_IDLE");
    CHECK("LAN_STATUS", "LAN_IDLE");
}

static void order_grid(QRDesktopBus &hold) {
    auto &s = hold.campaign;
    for (int rule : {0, 1, 2, 3, 4}) {
        s.rules = rule;
        for (int side = 0; side <= 3; ++side) {
            hold.side_observed = hold.order_team = qr_side_code(7, rule, side);
            const auto context = "7 " + std::to_string(rule) + " " + std::to_string(side);
            const bool playing = rule >= 3 && (side == 1 || side == 2);
            assert(side_control(hold, rule, "ORDER_STATUS 7") == (playing ? "ORDERS " + context : "BUSY"));
            assert(!hold.side_request);
            for (int id = 0; id <= 7; ++id) {
                const bool valid = playing && (id <= 4 || (rule == 3 ? id == 5 : id >= 6));
                const auto request = "ORDER " + context + " " + std::to_string(id);
                assert(side_control(hold, rule, request) == (valid ? "QUEUED" : "BUSY"));
                assert(hold.side_request == qr_order_code(7, rule, side, id));
                assert(bool(hold.side_request) == valid && !hold.order_dispatched);
                hold.side_request = 0;
            }
        }
    }

    s.rules = 3;
    const LONG64 red = qr_side_code(7, 3, 1);
    hold.side_observed = hold.order_team = red;
    for (auto request : {"ORDER_STATUS", "ORDER_STATUS 07", "ORDER_STATUS 8", "ORDER_STATUS 7 ",
                         "ORDER", "ORDER 7 3 1", "ORDER 7 3 1 0 1", "ORDER 6 3 1 0", "ORDER 7 4 1 0",
                         "ORDER 7 3 2 0", "ORDER 07 3 1 0", "ORDER 7 03 1 0", "ORDER 7 3 01 0",
                         "ORDER 7 3 1 00", "ORDER 7 3 1 +1", "ORDER 7 3 1 -1", "ORDER 7 3 1 8",
                         "ORDER 7 3 1 4294967296", "ORDER 7 3 1 0;quit", "ORDER 7 3 1 0\n",
                         "ORDER 7 3 1 0 ", "ORDER 7  3 1 0", "ORDER 7 3 1 everyone roam"}) {
        assert(side_control(hold, 3, request) == "BUSY" && !hold.side_request);
    }
    const std::string order = "ORDER 7 3 1 0";
    assert(side_control(hold, 3, order + '\0') == "BUSY" && !hold.side_request);
    auto blocked = [&](auto &field, auto value) {
        const auto saved = field;
        field = value;
        assert(side_control(hold, 3, "ORDER_STATUS 7") == "BUSY");
        assert(side_control(hold, 3, order) == "BUSY" && !hold.side_request);
        field = saved;
    };
    blocked(hold.order_team, 0);
    blocked(hold.order_team, qr_side_code(7, 3, 2));
    blocked(hold.order_team, qr_side_code(6, 3, 1));
    blocked(hold.side_observed, qr_side_code(7, 3, 2));
    blocked(hold.pause_request, 0);
    blocked(hold.pause_applied, 0);
    blocked(hold.version, 0x51524403);
    blocked(s.rules, 4);
    blocked(s.base.connected, 0);
    blocked(s.base.displayed, 0);
    blocked(s.base.epoch, 8);
    blocked(s.base.shutdown, 1);
    blocked(s.rejected, 1);
    hold.side_observed = hold.order_team = qr_side_code(6, 3, 1);
    assert(side_control(hold, 3, "ORDER_STATUS 7") == "BUSY");
    assert(side_control(hold, 3, order) == "BUSY" && !hold.side_request);
    hold.side_observed = hold.order_team = red;

    assert(side_control(hold, 3, order) == "QUEUED");
    assert(side_control(hold, 3, order) == "BUSY");
    assert(side_control(hold, 3, "SIDE 7 2") == "BUSY");
    assert(hold.side_request == qr_order_code(7, 3, 1, 0));
    hold.side_request = 0;
    assert(side_control(hold, 3, "SIDE 7 2") == "QUEUED");
    assert(side_control(hold, 3, order) == "BUSY");
    assert(hold.side_request == qr_side_code(7, 3, 2));
    assert(hold.side_observed == red && hold.order_team == red && !hold.order_dispatched);
    hold.side_request = hold.order_team = 0;
}

static void campaign_grid() {
    using namespace desktop;
    CHECK("RESULT", "RESULT_UNAVAILABLE");
    CHECK("ORDER_STATUS 7", "BUSY");
    CHECK("ORDER 7 3 1 0", "BUSY");
    campaign = {};
    for (int i = 0; i < 26; ++i) {
        qr::Stage stage{"arena" + std::to_string(i), "Synthetic", {"One"}, 10 + i, i};
        if (i % 2) stage.opponents.push_back("Two");
        campaign.stages.push_back(stage);
    }

    // Match owns one anonymous mapping across the grid. Leave process, job
    // and work empty so destruction only releases the mapping and its view.
    game = std::make_unique<Match>();
    game->mode = 1;
    game->mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, nullptr, PAGE_READWRITE, 0,
                                       sizeof(QRDesktopBus), nullptr);
    if (!game->mapping) std::exit(4);
    game->data = static_cast<QRBus *>(MapViewOfFile(game->mapping, FILE_MAP_ALL_ACCESS,
                                                   0, 0, sizeof(QRDesktopBus)));
    if (!game->data) std::exit(5);
    auto &s = *reinterpret_cast<QRCampaignBus *>(game->data);
    CHECK("FINALIZE", "RESULT_UNAVAILABLE");
    auto verify = [](bool ok, int line) {
        if (!ok) {
            std::cerr << "campaign line " << line << " stage " << game->stage
                      << " skill " << game->skill << '\n';
            std::exit(6);
        }
    };
    auto &hold = *reinterpret_cast<QRDesktopBus *>(game->data);
    hold.version = QR_DESKTOP_CONTROLS;
    hold.pause_request = hold.pause_applied = s.base.connected = 1;
    s.base.epoch = 7;
    s.base.magic = QR_MAGIC;
    s.base.displayed = 1;
    verify(match_hold(hold, 7), __LINE__);
    order_grid(hold);
    s.rules = 3;
    hold.side_observed = qr_side_code(7, 3, 1);
    verify(side_control(hold, 3, "SIDE_STATUS 7") == "SIDE 7 3 1", __LINE__);
    for (auto request : {"SIDE 7 0", "SIDE 7 1", "SIDE 7 4", "SIDE 6 2", "SIDE 07 2",
                         "SIDE 7 2 ", "SIDE 7 02", "SIDE 7 2;quit", "SIDE_STATUS 8"}) {
        verify(side_control(hold, 3, request) == "BUSY" && !hold.side_request, __LINE__);
    }
    verify(side_control(hold, 4, "SIDE 7 2") == "BUSY", __LINE__);
    verify(side_control(hold, 3, "SIDE 7 2") == "QUEUED", __LINE__);
    verify(side_control(hold, 3, "SIDE 7 3") == "BUSY", __LINE__);
    verify(hold.side_request == qr_side_code(7, 3, 2) &&
           hold.side_observed == qr_side_code(7, 3, 1), __LINE__);
    hold.side_request = 0;
    hold.pause_applied = 0;
    verify(side_control(hold, 3, "SIDE 7 3") == "BUSY" && !hold.side_request, __LINE__);
    hold.pause_applied = 1;
    hold.side_observed = qr_side_code(6, 3, 1);
    verify(side_control(hold, 3, "SIDE 7 2") == "BUSY" && !hold.side_request, __LINE__);
    hold.side_observed = 0;
    campaign.roster.arenas.push_back({"yard", "Yard", 15});
    std::strcpy(s.map, "yard");
    game->rules = {0, 3, 10, 0, 0, 10, 0, 1, 0, {{0, 2, 2}}};
    s.frags = s.warmup = 10;
    s.slots = 2;
    s.count = s.bot_count = 1;
    s.player_team = 2;
    verify(!skirmish_rules(), __LINE__);
    s.player_team = 1;
    verify(skirmish_rules(), __LINE__);
    game->skirmish_epoch = 7;
    // A private unsignaled event supplies the same zero-time wait result
    // as a live child. Exercise the public dispatcher without a game.
    HANDLE running = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    verify(running != nullptr, __LINE__);
    game->process = running;
    bus = game->data;
    CHECK("ROUND_STATUS", "PLAYING");
    s.base.end_count = 1;
    CHECK("ROUND_STATUS", "PLAYING"); // Intermission started, no exit yet.
    hold.round_exit_epoch = 6;
    CHECK("ROUND_STATUS", "SKIRMISH_INVALID");
    hold.round_exit_epoch = 8;
    CHECK("ROUND_STATUS", "SKIRMISH_INVALID");
    hold.round_exit_epoch = 7;
    CHECK("ROUND_STATUS", "FINISHED 7");
    s.base.connected = 0;
    s.base.epoch = 8;
    CHECK("ROUND_STATUS", "FINISHED 7"); // Delayed poll after automatic restart.
    s.base.epoch = 7;
    s.base.connected = 1;
    game->stage = 0;
    CHECK("ROUND_STATUS", "SKIRMISH_INVALID");
    game->stage = -1;
    game->replay = true;
    CHECK("ROUND_STATUS", "SKIRMISH_INVALID");
    game->replay = false;
    game->skirmish_epoch = 0;
    CHECK("ROUND_STATUS", "SKIRMISH_INVALID");
    game->skirmish_epoch = 7;
    s.rejected = 1;
    CHECK("ROUND_STATUS", "SKIRMISH_INVALID");
    s.rejected = 0;
    hold.round_exit_epoch = s.base.end_count = 0;
    CHECK("RECORD_STATUS 7", "READY");
    for (auto bad : {"RECORD_START 6", "RECORD_START 07", "RECORD_START 7 path",
                     "RECORD_STOP 7", "RECORD_START 7;quit", "RECORD_START 7 "})
        CHECK(bad, "BUSY");
    hold.pause_applied = 0;
    CHECK("RECORD_START 7", "BUSY");
    hold.pause_applied = 1;
    CHECK("RECORD_START 7", "QUEUED");
    verify(hold.record_request == qr_record_code(7, 1), __LINE__);
    CHECK("RECORD_START 7", "BUSY");
    hold.record_request = 0;
    hold.record_state = 1;
    CHECK("RECORD_STATUS 7", "RECORDING");
    CHECK("RECORD_STOP 7", "QUEUED");
    verify(hold.record_request == qr_record_code(7, 0), __LINE__);
    hold.record_request = hold.record_state = 0;
    game->replay = true;
    game->pin = "uncommitted";
    selected_content[1].mode = 1;
    selected_content[1].verified = "candidate";
    hold.playback = 2;
    hold.demo_target = 875;
    hold.demo_ms = 800;
    CHECK("STATUS", "CONNECTING");
    CHECK("ACCEPT", "CONNECTING");
    CHECK("DEMO_RATE 2", "BUSY");
    hold.demo_ms = 875;
    CHECK("DEMO_TIME", "TIME 875");
    for (auto bad : {"DEMO_RATE 3", "DEMO_RATE 17", "DEMO_RATE -1", "DEMO_RATE 04",
                     "DEMO_RATE 2;quit", "DEMO_RATE 0 ", "DEMO_RATE 99999999999"})
        CHECK(bad, "BUSY");
    for (LONG rate : {0, 1, 2, 4, 8, 16}) {
        CHECK("DEMO_RATE " + std::to_string(rate), "READY");
        verify(hold.demo_rate == rate, __LINE__);
    }
    CHECK("ACCEPT", "READY");
    verify(game->pin == "uncommitted" && selected_content[1].verified == "candidate", __LINE__);
    game->pin.clear();
    selected_content[1] = {};
    CHECK("RECORD_START 7", "BUSY");
    hold.playback = 3;
    CHECK("STATUS", "DEMO_END");
    hold.playback = -1;
    CHECK("STATUS", "DEMO_INVALID");
    game->replay = false;
    hold.playback = 0;
    hold.side_observed = hold.order_team = qr_side_code(7, 3, 1);
    game->rules.bots.push_back({1, 3, 1});
    ++s.slots;
    ++s.bot_count;
    ++s.count;
    // The catalog stays in the host. A held request carries a numeric
    // selection, never a command, client number or arbitrary bot name.
    campaign.roster.bots = {"Alpha", "Bravo"};
    campaign.characters = {"alpha", "bravo"};
    s.bots[0] = {"Alpha", "alpha", 2, 2};
    s.bots[1] = {"Bravo", "bravo", 1, 3};
    hold.lineup_revision = 1;
    CHECK("LINEUP_STATUS 7", "LINEUP 7 3 1 1 2 2 0 2 2 1 3 1");
    CHECK("BOT_ADD 7 3 1 1 1 3 1", "BUSY");
    CHECK("BOT_DROP 7 3 1 1 0", "BUSY");
    campaign.characters[1] = "ALPHA";
    s.bots[1] = {"Bravo", "ALPHA", 2, 2};
    CHECK("LINEUP_STATUS 7", "BUSY");
    CHECK("BOT_DROP 7 3 1 1 1", "BUSY");
    campaign.characters[1] = "bravo";
    s.bots[1] = {"Bravo", "bravo", 1, 3};
    CHECK("BOT_DROP 7 3 1 1 1", "QUEUED");
    verify(hold.side_request == qr_bot_code(7, 3, 1, 1) && hold.edit_revision == 1, __LINE__);
    CHECK("LINEUP_STATUS 7", "BUSY");
    CHECK("ORDER 7 3 1 3", "BUSY");
    hold.side_request = 0;
    --s.bot_count;
    --s.count;
    CHECK("LINEUP_STATUS 7", "BUSY");
    hold.lineup_revision = 2;
    CHECK("LINEUP_STATUS 7", "LINEUP 7 3 1 2 2 1 0 2 2");
    for (auto request : {"LINEUP_STATUS 07", "BOT_ADD 7 3 1 1 1 3 1", "BOT_ADD 7 3 1 2 01 3 1",
                         "BOT_ADD 7 3 1 2 2 3 1", "BOT_ADD 7 3 1 2 1 6 1", "BOT_ADD 7 3 1 2 1 3 0",
                         "BOT_ADD 7 3 1 2 1 3 1;quit", "BOT_ADD 7 3 1 2 1 3 1 ", "BOT_ADD 7 3 2 2 1 3 1",
                         "BOT_DROP 7 3 1 2 0", "BOT_DROP 7 3 1 2 1", "BOT_DROP 6 3 1 2 0"}) {
        verify(command(request) == "BUSY" && !hold.side_request, __LINE__);
    }
    hold.pause_applied = 0;
    CHECK("BOT_ADD 7 3 1 2 1 3 1", "BUSY");
    hold.pause_applied = 1;
    campaign.characters[1] = "ALPHA";
    CHECK("BOT_ADD 7 3 1 2 1 2 2", "BUSY");
    campaign.characters[1] = "bravo";
    CHECK("BOT_ADD 7 3 1 2 1 3 1", "QUEUED");
    verify(hold.side_request == qr_bot_code(7, 3, 1, -1) && hold.edit_revision == 2 &&
           !std::strcmp(hold.addition.name, "Bravo") && !std::strcmp(hold.addition.character, "bravo") &&
           hold.addition.skill == 3 && hold.addition.team == 1, __LINE__);
    CHECK("BOT_ADD 7 3 1 2 0 4 2", "BUSY");
    verify(!std::strcmp(hold.addition.name, "Bravo"), __LINE__);
    hold.side_request = 0;
    ++s.bot_count;
    ++s.count;
    hold.lineup_revision = 1;
    campaign.roster.bots.clear();
    campaign.characters.clear();
    auto status = command("ORDER_STATUS 7");
    auto queued = command("ORDER 7 3 1 3");
    auto code = hold.side_request;
    hold.side_request = 0;
    game->mode = 2;
    auto wrong_mode = command("ORDER 7 3 1 3");
    game->mode = 1;
    game->stage = 0;
    auto in_campaign = command("ORDER_STATUS 7");
    game->stage = -1;
    bus = nullptr;
    game->process = nullptr;
    CloseHandle(running);
    verify(status == "ORDERS 7 3 1" && queued == "QUEUED" && code == qr_order_code(7, 3, 1, 3), __LINE__);
    verify(wrong_mode == "BUSY" && in_campaign == "BUSY" && !hold.side_request, __LINE__);
    game->rules.bots.pop_back();
    --s.slots;
    --s.bot_count;
    --s.count;
    hold.side_observed = hold.order_team = 0;
    s.player_team = 2;
    verify(!skirmish_rules(), __LINE__);
    s.base.epoch = 8; // A warmup restart retained a player-requested switch.
    verify(skirmish_rules(), __LINE__);
    s.player_team = 3;
    verify(skirmish_rules(), __LINE__);
    s.player_team = 0;
    verify(!skirmish_rules(), __LINE__);
    game->rules.rule = s.rules = 1;
    game->rules.team = 0;
    s.player_team = 3;
    verify(skirmish_rules(), __LINE__); // Duel rotation to spectator.
    s.player_team = 1;
    verify(!skirmish_rules(), __LINE__);
    s.base.epoch = 6;
    s.player_team = 0;
    verify(!skirmish_rules(), __LINE__);
    s.base.epoch = 7;
    game->rules = {};
    game->skirmish_epoch = 0;
    s.warmup = 0;
    for (auto *flag : {&s.base.shutdown, &s.rejected}) {
        *flag = 1;
        verify(!match_hold(hold, 7), __LINE__);
        *flag = 0;
    }
    s.base.epoch = 8;
    verify(!match_hold(hold, 7), __LINE__);
    hold.pause_applied = 0;
    verify(!match_hold(hold, 8), __LINE__);
    hold.pause_request = s.base.connected = 0;
    s.rules = 2;
    s.player = 1;
    s.base.shots = s.base.human_moved = s.base.bot_moved = 1;
    constexpr char win[] = "postgame 2 1 60 2 3 4 8 1 1 0 8 0 1 3";
    constexpr char defeat[] = "postgame 3 1 10 0 0 0 -1 0 2 0 6 0 1 2 1 2 -1";
    for (int i = 0; i < 26; ++i) {
        game->stage = i;
        const bool loss = i % 2;
        std::snprintf(s.map, sizeof(s.map), "Arena%d", i);
        s.frags = 10 + i;
        s.minutes = i;
        s.count = s.bot_count = loss ? 2 : 1;
        std::strcpy(s.postgame, loss ? defeat : win);
        for (int skill = 1; skill <= 5; ++skill) {
            s.skill = game->skill = skill;
            s.base.epoch = s.result_epoch = i * 5 + skill;
            s.base.respawn_player = loss;
            s.result_ready = 0;
            game->accepted_epoch = 0;
            verify(!campaign_rules() && accept_campaign_frame() && !game->pending_selection, __LINE__);
            verify(campaign_rules(), __LINE__);
            CHECK("RESULT", "PLAYING");
            verify(InterlockedCompareExchange(&s.result_ready, 1, 0) == 0, __LINE__);
            const auto result = "RESULT {\"index\":" + std::to_string(i) +
                ",\"skill\":" + std::to_string(skill) + ",\"activity\":true," +
                (loss ? R"("respawn":true,"rank":3,"score":-1,"awards":[0,0,0,0,-1,0],"board":[)"
                        R"({"place":1,"score":6,"slot":2,"player":false},)"
                        R"({"place":2,"score":2,"slot":0,"player":false},)"
                        R"({"place":3,"score":-1,"slot":1,"player":true}]})"
                      : R"("respawn":false,"rank":1,"score":8,"awards":[1,2,3,4,8,1],"board":[)"
                        R"({"place":1,"score":8,"slot":1,"player":true},)"
                        R"({"place":2,"score":3,"slot":0,"player":false}]})");
            CHECK("RESULT", result);
            CHECK("FINALIZE", result);
            verify(s.result_ready == 1, __LINE__);
            if (loss) {
                // Simulate fresh publications with slots in reverse catalog order.
                auto &ids = hold.opponent_by_slot;
                s.result_ready = 0;
                ids[2] = 2;
                ids[0] = 1;
                s.result_ready = 1;
                const auto named = result.substr(0, result.find('[', result.find("\"board\"")) + 1) +
                    R"({"place":1,"score":6,"slot":2,"player":false,"opponent":"Two"},)"
                    R"({"place":2,"score":2,"slot":0,"player":false,"opponent":"One"},)"
                    R"({"place":3,"score":-1,"slot":1,"player":true}]})";
                CHECK("RESULT", named);
                CHECK("FINALIZE", named);
                s.result_ready = 0;
                ids[2] = 1;
                s.result_ready = 1;
                CHECK("RESULT", result);
                s.result_ready = 0;
                ids[0] = 3;
                ids[2] = 255;
                s.result_ready = 1;
                CHECK("FINALIZE", result);
                s.result_ready = 0;
                ids[2] = ids[0] = 0;
                s.result_ready = 1;
            }
        }
    }

    // Change one observation at a time on the last otherwise valid result.
    auto mismatch = [&](auto &field, auto bad, int line) {
        const auto saved = field;
        field = bad;
        verify(!campaign_rules() && standings(false) == "RESULT_INVALID", line);
        field = saved;
    };
    mismatch(s.rules, 0, __LINE__);
    mismatch(s.skill, 4, __LINE__);
    mismatch(s.frags, 34, __LINE__);
    mismatch(s.minutes, 24, __LINE__);
    mismatch(s.map[0], 'B', __LINE__);
    mismatch(s.map[sizeof(s.map) - 1], 'x', __LINE__);
    mismatch(s.count, 1, __LINE__);
    mismatch(s.bot_count, 1, __LINE__);
    CHECK("STAGE_ROSTER", "READY");
    s.bot_count = 0;
    CHECK("STAGE_ROSTER", "PENDING");
    CHECK("RESULT", "RESULT_INVALID");
    s.bot_count = 2;
    s.rejected = 1;
    CHECK("STAGE_ROSTER", "STAGE_RULES");
    s.rejected = 0;
    mismatch(s.player_team, 1, __LINE__);
    mismatch(s.rejected, 1, __LINE__);
    mismatch(game->stage, 26, __LINE__);
    campaign.stages.back().opponents.pop_back();
    verify(!campaign_rules(), __LINE__);
    campaign.stages.back().opponents.push_back("Two");

    for (auto flag : {&s.base.shots, &s.base.human_moved, &s.base.bot_moved,
                      &s.base.wrong, &s.base.overflow}) {
        const LONG saved = *flag;
        *flag = !saved;
        verify(standings(false).find("\"activity\":false,") != std::string::npos, __LINE__);
        *flag = saved;
    }

    for (bool pending : {false, true}) {
        game->accepted_epoch = 0;
        s.bot_count = pending ? 0 : 2;
        verify(accept_campaign_frame() && game->pending_selection == pending, __LINE__);
        s.bot_count = 2;
        ++s.base.epoch;
        ++s.result_epoch;
        verify(!accept_campaign_frame(), __LINE__);
        CHECK("RESULT", "RESULT_INVALID");
        CHECK("FINALIZE", "RESULT_INVALID");
        --s.result_epoch;
        --s.base.epoch;
    }
    --s.result_epoch;
    CHECK("RESULT", "RESULT_INVALID");
    ++s.result_epoch;
    s.player = 0;
    CHECK("RESULT", "RESULT_INVALID");
    s.player = 1;
    s.result_ready = -1;
    CHECK("FINALIZE", "RESULT_INVALID");
    s.result_ready = 1;
    std::strcpy(s.postgame, win);  // One opponent reported for a two-opponent stage.
    CHECK("RESULT", "RESULT_INVALID");
    s.postgame[0] = 0;
    CHECK("RESULT", "RESULT_INVALID");
    s.result_ready = 0;
    CHECK("FINALIZE", "PLAYING");
    verify(InterlockedCompareExchange(&s.result_ready, 1, 0) == -2, __LINE__);
    CHECK("RESULT", "PLAYING");
    game.reset();
    campaign = {};
}

int main() {
    namespace fs = std::filesystem;
    owner = std::this_thread::get_id();
    campaign_grid();
    auto root = fs::current_path();
    const auto home = "ROOT " + (root / "home").u8string();
    const auto other = "ROOT " + (root / "other").u8string();
    const auto select = "CONTENT 1 " + (root / "source folder").generic_u8string();
    CHECK("CONTENT 2 ", "ROOT_UNSAFE");
    CHECK(home, "READY");
    CHECK("LAN_STATUS", "LAN_IDLE");
    CHECK("LAN_STATUS_TIMED", "LAN_IDLE");
    ping_check(false);
    ping_check(true);
    for (auto args : {"1 0 0", "2 4 0", "2 0 1", "3 0 -1", "3 0 00", "2 0", "1 2 0",
                      "4 0 0", "2 +0 0", "2 0 0 ", "2 0 0 quit", "2 0 4294967296"})
        CHECK(std::string("LAN_FILES ") + args, "LAN_INVALID");
    CHECK("LAN_FILES 2 0 0", "CHECKING");
    CHECK(other, "BUSY");
    CHECK("LAN_STATUS", "INPUT_LAYOUT", "CHECKING");
    CHECK("LAN_FILES 2 0 0", "CHECKING");
    CHECK("STOP", "IDLE", "STOPPING");
    CHECK("LAN_STATUS", "LAN_IDLE");
    for (auto args : {"", "play 127.0.0.1 127.0.0.2 27980", "host 127.0.0.1 127.0.0.2 027980",
                      "host 127.0.0.1 127.0.0.1 27980", "join 127.0.0.1 10.1.1.1 27980",
                      "join 127.0.0.1 127.0.0.2 12", "spectate localhost 127.0.0.2 27980"})
        CHECK(std::string("LAN_PEER 2 0 0 ") + args, "LAN_INVALID");
    CHECK("LAN_PEER 2 0 0 host 127.0.0.1 127.0.0.2 27980", "CHECKING");
    CHECK("LAN_STATUS", "INPUT_LAYOUT", "CHECKING");
    assert(!peer_link.active() && !peer_plan.port);
    CHECK("LAN_PEER 2 0 0 join 127.0.0.1 127.0.0.2 27980", "CHECKING");
    CHECK("STOP", "IDLE", "STOPPING");
    assert(!peer_link.active() && !peer_plan.port);
    peer_plan = {qr::peer::Kind::join, "127.0.0.1", "127.0.0.2", 27980};
    desktop::cancelled = false;
    desktop::checking_lan = std::async(std::launch::async, [] {
        return qr::peer::Identity{2, 0, 71, {1}, {2}, {3}};
    });
    CHECK("LAN_STATUS", "LAN_WAIT", "CHECKING");
    assert(peer_link.active() && !peer_plan.port);
    CHECK(other, "BUSY");
    CHECK("DEMO_LIST 1", "BUSY");
    CHECK("STOP", "IDLE", "STOPPING");
    CHECK("LAN_STATUS", "LAN_IDLE");
    CHECK("LAN_STATUS_TIMED", "LAN_IDLE");
    assert(!peer_link.active() && !peer_plan.port);
    CHECK("DEMO_LIST 4", "DEMO_INVALID");
    CHECK("DEMO_LIST 1", "CHECKING");
    CHECK(other, "BUSY");
    CHECK("DEMO_LIST_STATUS", "DEMOS", "CHECKING");
    CHECK("PLAY_DEMO 1 ../source", "DEMO_INVALID");
    CHECK("PLAY_DEMO 1 20260230090909-0000000000000000", "DEMO_INVALID");
    for (auto suffix : {"", " 0", " -1 4", " 01 4", " 777 5", " 0 04", " 2147483648 4", " 0 0 quit"})
        CHECK(std::string("SEEK_DEMO 1 20260201090909-0000000000000000") + suffix, "DEMO_INVALID");
    CHECK("DEMO_LIST 2", "CHECKING");
    CHECK("STOP", "IDLE", "STOPPING");
    CHECK("MATCH_STORAGE 1 " + (root / "home").u8string(), "ENGINE_EXIT");
    CHECK("CONTENT 1 ", "CHECKING");
    CHECK("CONTENT_STATUS", "INPUT_MISSING", "CHECKING");
    CHECK(select, "CHECKING");
    CHECK(other, "BUSY");
    CHECK("STOP", "IDLE", "STOPPING");
    CHECK("CONTENT_USE 1", "INPUT_MODE");
    CHECK(select, "CHECKING");
    CHECK("CONTENT_STATUS", "VERIFIED 1", "CHECKING");
    CHECK("CONTENT_USE 2", "INPUT_MODE");
    CHECK("CONTENT_DISCARD", "READY");
    CHECK("CONTENT_USE 1", "INPUT_MODE");
    CHECK(select, "CHECKING");
    CHECK("CONTENT_STATUS", "VERIFIED 1", "CHECKING");
    CHECK("CONTENT_USE 1", "READY");
    CHECK("CONTENT_USE 1", "INPUT_MODE");
    CHECK("CONTENT 2 ", "CHECKING");
    CHECK("CONTENT_STATUS", "VERIFIED 2", "CHECKING");
    CHECK("CONTENT_USE 2", "READY");
    fs::remove(root / "runtime/free/support.pk3");
    CHECK("CONTENT 2 ", "CHECKING");
    CHECK("CONTENT_STATUS", "RUNTIME_INVALID", "CHECKING");
    CHECK("STOP", "IDLE", "STOPPING");
    CHECK(home, "READY");
    CHECK("CONTENT 1 ", "CHECKING");
    CHECK("CONTENT_STATUS", "VERIFIED 1", "CHECKING");
    CHECK("CONTENT_DISCARD", "READY");
    fs::rename(root / "replacement.pk3", root / "source folder/baseq3/pak0.pk3");
    CHECK("CONTENT 1 ", "CHECKING");
    CHECK("CONTENT_STATUS", "INPUT_CHANGED", "CHECKING");
    CHECK("CATALOG ", "CHECKING");
    CHECK("CATALOG_STATUS", "INPUT_CHANGED", "CHECKING");
    CHECK("START 1 ", "CHECKING");
    CHECK("STATUS", "INPUT_CHANGED", "CHECKING");
    CHECK(other, "READY");
    CHECK("CONTENT 1 ", "CHECKING");
    CHECK("CONTENT_STATUS", "INPUT_MISSING", "CHECKING");
    CHECK("STOP", "IDLE", "STOPPING");
    desktop::exit_uncertain = true;
    CHECK("STOP", "STOP_FAILED");
    CHECK("MATCH 0 0 20 10 0 0 0 0 0 1 0 3 0", "STOP_FAILED");
    CHECK("START 1 ", "STOP_FAILED");
}
"""


FILES = ("ioquake3.exe", "renderer_opengl1.dll", "SDL2.dll", "support.pk3")


def digest(data):
    return hashlib.sha256(data).hexdigest()


@unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                     "Needs Windows, an external lab and g++")
class RuntimeCheckTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        lab = prep.external("QUADRAY_LAB")
        temp = tempfile.TemporaryDirectory(dir=lab, prefix="runtime-")
        cls.addClassCleanup(temp.cleanup)
        cls.work = Path(temp.name)
        cls.runner = cls.work / "check.exe"
        (cls.work / "check.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
        include = Path(__file__).resolve().parents[1] / "integration"
        env = dict(os.environ, TEMP=temp.name, TMP=temp.name, TMPDIR=temp.name)
        subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-O1",
                        "-I", include, "check.cpp", "-o", cls.runner, "-lbcrypt", "-lz"],
                       cwd=cls.work, env=env, check=True, timeout=120)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=self.work)
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.expected = {}
        self.hashes = {}
        for mode, name in enumerate(("classic", "free", "live"), 1):
            folder = self.root / "runtime" / name
            folder.mkdir(parents=True)
            hashes = []
            for filename in FILES[:3 if mode == 1 else 4]:
                data = f"{name}/{filename}".encode("ascii")
                (folder / filename).write_bytes(data)
                hashes.append(digest(data))
            manifest = ("\n".join([f"QR_DESKTOP_1_{mode}", *hashes]) + "\n").encode("ascii")
            (folder / "build.txt").write_bytes(manifest)
            self.expected[mode] = digest(manifest)
            self.hashes[mode] = hashes

    def check(self, mode, action="full", fault=None):
        result = subprocess.run([self.runner, str(mode), action, *self.expected.values()],
                                cwd=self.root, capture_output=True, timeout=10)
        self.assertEqual(result.stderr, b"")
        self.assertEqual(result.returncode, 2 if fault else 0)
        self.assertEqual(result.stdout.decode("ascii").splitlines(), [fault] if fault else self.hashes[mode])

    def test_all_profiles_read_only(self):
        def snapshot():
            return {p: p.read_bytes() if p.is_file() else None for p in self.root.rglob("*")}

        before = snapshot()
        for mode in (1, 2, 3):
            self.check(mode)
            self.check(mode, "manifest")
        self.assertEqual(snapshot(), before)

    @unittest.skipUnless(os.environ.get("QUADRAY_GODOT"), "Needs the external Godot editor")
    def test_native_selection_lifetime(self):
        headers = self.work.parent/"ioq3"/"code"/"thirdparty"/"SDL2-2.32.8"/"include"
        if not headers.is_dir():
            self.skipTest("Missing external SDL source tree")
        for folder in ("home", "other"):
            (self.root/folder).mkdir()
        base = self.root/"source folder"/"baseq3"
        base.mkdir(parents=True)
        for i in range(10):
            file = base/f"pak{i}.pk3" if i < 9 else self.root/"replacement.pk3"
            with zipfile.ZipFile(file, "x") as archive:
                archive.writestr("asset", bytes([i]))
        literals = ", ".join(f'"{value}"' for value in self.expected.values())
        (self.root/"runtime_hashes.h").write_text(
            'constexpr const char *runtime_hashes[] = {"", ' + literals + '};\n'
            'constexpr const char sound_hash[] = "";\n', encoding="ascii", newline="\n")
        (self.root/"control.cpp").write_text(CONTROL, encoding="ascii", newline="\n")
        env = dict(os.environ, **{key: str(self.root) for key in
                   ("TEMP", "TMP", "TMPDIR", "APPDATA", "LOCALAPPDATA", "USERPROFILE")})
        include = Path(__file__).resolve().parents[1]/"integration"
        subprocess.run([env["QUADRAY_GODOT"], "--headless", "--dump-gdextension-interface"],
                       cwd=self.root, env=env, check=True, capture_output=True, timeout=30)
        subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-O1",
                        "-DQR_DESKTOP", "-DSDL_MAIN_HANDLED", "-I.", "-I", include, "-I", headers,
                        "control.cpp", "-o", "control.exe", "-lwinmm", "-lbcrypt", "-lcrypt32", "-lws2_32", "-lz"],
                       cwd=self.root, env=env, check=True, timeout=120)
        subprocess.run([self.root/"control.exe"], cwd=self.root, env=env, check=True, timeout=30)
        for folder in ("home", "other"):
            self.assertEqual(list((self.root/folder).iterdir()), [])

    def test_manifest_swap(self):
        runtime = self.root / "runtime"
        free = runtime / "free" / "build.txt"
        free.write_bytes((runtime / "live" / "build.txt").read_bytes())
        self.check(2, "manifest", "FILE_HASH")
        self.expected[2] = digest(free.read_bytes())
        self.check(2, "manifest", "BUILD_VERSION")

    def test_authenticated_malformed_fields(self):
        file = self.root / "runtime" / "classic" / "build.txt"
        valid = file.read_bytes()
        first = self.hashes[1][0].encode("ascii")
        for data in (valid[:-65], valid + first + b"\n", valid[:-1], valid + b"extra",
                     valid.replace(first, first[:-1]), valid.replace(first, b"z" * 64),
                     valid.replace(b"\n", b" ", 1), valid[:-1] + b"\0"):
            with self.subTest(data=data):
                file.write_bytes(data)
                self.expected[1] = digest(data)
                self.check(1, "manifest", "BUILD_VERSION")

    def test_payload_changes(self):
        for filename in FILES:
            with self.subTest(filename=filename):
                file = self.root / "runtime" / "free" / filename
                original = file.read_bytes()
                file.write_bytes(b"changed")
                self.check(2, "manifest")
                self.check(2, fault="FILE_HASH")
                file.write_bytes(original)
        (self.root / "runtime" / "live" / "support.pk3").unlink()
        self.check(3, fault="FILE_UNSAFE")
        self.check(1)

    def test_modes_and_cancellation(self):
        for mode in (-1, 0, 4):
            self.check(mode, fault="INPUT_MODE")
        self.check(3, "cancel", "CANCELLED")
        self.expected[3] = ""
        self.check(3, fault="BUILD_VERSION")
        self.check(2)
