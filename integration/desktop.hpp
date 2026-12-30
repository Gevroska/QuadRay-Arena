// SPDX-License-Identifier: GPL-2.0-or-later
// One child simulation per match. Only the owner thread changes the active mapping.
// The worker may hash inputs and create the child, never call a Godot API.
#pragma once
#include "desktop_inputs.hpp"
#include "runtime_check.hpp"
#include "peer_content.hpp"
#include "demo_store.hpp"
#include <algorithm>
#include <array>
#include <runtime_hashes.h>
#include "skirmish.hpp"
#include "preferences.hpp"
#include "standings.h"
#include <iomanip>
#include <chrono>
#include <cstring>
#include <atomic>
#include <fstream>
#include <future>
#include <locale>
#include <sstream>
#include <string_view>
#include <map>
#include <memory>
#include <vector>
#include <bcrypt.h>

namespace desktop {
namespace fs = std::filesystem;
using qr::Fault;

// An unconfirmed process exit poisons this player's ability to start a new
// simulation. The owner must close the application before another attempt.
inline std::atomic_bool exit_uncertain{false};

struct Match {
    HANDLE mapping = nullptr, process = nullptr, job = nullptr;
    QRBus *data = nullptr;
    HANDLE timing_handle = nullptr;
    QRLatencyFrames *frames = nullptr;
    QRFrameReader reader{};
    HANDLE world_handle = nullptr;
    QRWorld *world = nullptr;
    fs::path work;
    std::string pin;
    int mode = 0, stage = -1, skill = 0;
    LONG accepted_epoch = 0;
    LONG skirmish_epoch = 0;
    bool pending_selection = false;
    qr::Skirmish rules{};
    fs::path demo_root, demo_folder;
    std::string demo_key;
    bool replay = false;
    std::unique_ptr<qr::input_detail::Reader> demo_lock;
    bool archive_done = false, archive_ok = false;
    std::future<bool> archiving;

    void release_transport() noexcept {
        if (frames) UnmapViewOfFile(frames);
        if (timing_handle) CloseHandle(timing_handle);
        frames = nullptr;
        timing_handle = nullptr;
        reader = {};
        if (world) UnmapViewOfFile(world);
        if (world_handle) CloseHandle(world_handle);
        world = nullptr;
        world_handle = nullptr;
        if (data) UnmapViewOfFile(data);
        if (mapping) CloseHandle(mapping);
        data = nullptr;
        mapping = nullptr;
    }

    // Setup worker only, before child creation. If the optional section
    // leaves too little memory for the main bus, retry once without it.
    void map_transport(const std::wstring &name, bool path_view) {
        if (path_view) {
            const std::string session(name.begin(), name.end()); // Random ASCII identifier.
            world = qr_world_section(session.c_str(), &world_handle);
        }
        for (;;) {
            const DWORD size = sizeof(QRDesktopBus) + (world ? sizeof(LONG64) : 0);
            mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, nullptr, PAGE_READWRITE, 0,
                                         size, name.c_str());
            if (mapping && GetLastError() == ERROR_ALREADY_EXISTS) throw Fault("SESSION_ID");
            if (mapping) data = static_cast<QRBus *>(MapViewOfFile(mapping, FILE_MAP_ALL_ACCESS,
                                                                  0, 0, size));
            if (data) break;
            if (!world) throw Fault(mapping ? "MEMORY" : "SESSION_ID");
            release_transport();
        }
        data->magic = QR_MAGIC;
        reinterpret_cast<QRDesktopBus *>(data)->version = QR_DESKTOP_CONTROLS;
    }

    // The client has closed the recorder before publishing state 2.
    // Only the session worker may copy or hash its private file. The
    // session folder outlives that worker, including on early leave.
    bool archive() const noexcept {
        try {
            qr::safe_root(demo_folder);
            for (const int protocol : {71, 68}) {
                const auto source = demo_folder / ("qrcapture.dm_" + std::to_string(protocol));
                if (!qr::input_detail::exists_at(source)) continue;
                return !demos::save(demo_root, mode, demo_key, source, protocol).empty();
            }
        } catch (...) {}
        return false;
    }
    std::string record_status() {
        using namespace std::chrono_literals;
        auto &controls = *reinterpret_cast<QRDesktopBus *>(data);
        if (InterlockedCompareExchange64(&controls.record_request, 0, 0)) return "SAVING";
        const LONG status = InterlockedCompareExchange(&controls.record_state, 0, 0);
        if (!status) return "READY";
        if (status == 1) return "RECORDING";
        if (status != 2) return "FAILED";
        if (!archive_done) {
            if (!archiving.valid()) archiving = std::async(std::launch::async, [this] { return archive(); });
            if (archiving.wait_for(0s) != std::future_status::ready) return "SAVING";
            archive_ok = archiving.get();
            archive_done = true;
        }
        return archive_ok ? "SAVED" : "FAILED";
    }
    bool live() const { return process && WaitForSingleObject(process, 0) == WAIT_TIMEOUT; }
    // Called on the shutdown worker. The destructor also covers setup
    // failures and a cancelled match that never reached the main thread.
    bool close() noexcept {
        if (data) InterlockedExchange(&data->shutdown, 1);
        if (process && WaitForSingleObject(process, 4000) == WAIT_TIMEOUT)
            TerminateProcess(process, 1);
        if (job) CloseHandle(job);
        bool stopped = !process || WaitForSingleObject(process, 1000) == WAIT_OBJECT_0;
        if (!stopped) exit_uncertain = true;
        if (process) CloseHandle(process);
        process = job = nullptr;
        demo_lock.reset();
        bool saved = true;
        if (archiving.valid()) {
            archive_ok = archiving.get();
            archive_done = true;
        }
        if (data && !demo_folder.empty() && !replay) {
            const auto &control = *reinterpret_cast<const QRDesktopBus *>(data);
            if (control.record_state == 2) saved = archive_done ? archive_ok : (stopped && archive());
            else if (control.record_state || control.record_request) saved = false;
        }
        // Only a newly-created random match directory is ever assigned to work.
        // Retain a failed recording in its private session for recovery.
        // Never clean up when the folder identity or child exit is uncertain.
        if (stopped && saved && !work.empty()) {
            try {
                qr::safe_root(work);
                std::error_code ec;
                fs::remove_all(work, ec);
            } catch (...) {}
        }
        release_transport();
        work.clear();
        return saved;
    }
    ~Match() { close(); }
    Match() = default;
    Match(const Match &) = delete;
};
using Game = std::unique_ptr<Match>;
inline Game game;
inline std::future<Game> preparing;
inline fs::path state;
// Owner-thread selection. Copy the validated label into each launch request.
inline std::string player_name = "Player";
inline std::string setup_request;
inline std::atomic_bool cancelled{false};
inline std::future<bool> stopping;
inline std::future<std::vector<std::string>> demo_listing;

inline fs::path install() {
    wchar_t file[32768];
    const auto n = GetModuleFileNameW(nullptr, file, 32768);
    if (!n || n >= 32768) throw Fault("APP_PATH");
    return fs::path(file).parent_path();
}

inline std::wstring random_id() {
    unsigned char bytes[16];
    if (BCryptGenRandom(nullptr, bytes, sizeof(bytes), BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0)
        throw Fault("SESSION_ID");
    std::wstring result;
    for (auto v : bytes) {
        result += L"0123456789abcdef"[v >> 4];
        result += L"0123456789abcdef"[v & 15];
    }
    return result;
}

inline std::wstring legacy(const fs::path &path) {
    auto s = path.wstring();
    auto safe = [](const std::wstring &v) {
        if (v.empty() || v.size() >= 230) return false;
        for (auto c : v) if (c < 32 || c >= 127 || c == '"' || c == '+' || c == ';') return false;
        return true;
    };
    if (!safe(s)) {
        wchar_t shorter[260];
        DWORD n = GetShortPathNameW(s.c_str(), shorter, 260);
        if (!n || n >= 260 || !safe(shorter)) throw Fault("INPUT_PATH");
        return shorter;
    }
    return s;
}

inline bool valid_player(const std::string &name) {
    return !name.empty() && name.size() <= 31 && name.front() != ' ' && name.back() != ' ' &&
           name.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _.-") ==
               std::string::npos;
}

// Shared by the command line, local configuration and quick match summary.
namespace launch_defaults {
inline constexpr int rule = 0, frags = 3, minutes = 0, slots = 4;
inline constexpr std::string_view maps[] = {"", "q3dm1", "relay", "campgrounds"};
}

inline void settings(const fs::path &file, int mode, const qr::Skirmish &rules,
                     const std::string &player, const std::string &setup, const std::string &look) {
    if (!valid_player(player)) throw Fault("PLAYER_INVALID");
    std::string options;
    try { options = qr::preference_config(setup); }
    catch (const std::invalid_argument &) { throw Fault("SETUP_INVALID"); }
    std::ofstream out(file);
    out << "set s_musicvolume 0\n"
           "set s_muteWhenUnfocused 0\nset s_muteWhenMinimized 0\nset timelimit " << launch_defaults::minutes
        << "\nset fraglimit " << launch_defaults::frags << "\n"
           "set g_doWarmup 0\nset g_gravity 800\nset g_speed 320\nset pmove_fixed 0\nset pmove_msec 8\n"
           "set name \"" << player << "\"\nbind w +forward\nbind a +moveleft\nbind s +back\nbind d +moveright\n"
           "bind SPACE +moveup\nbind CTRL +movedown\nbind SHIFT +speed\nbind MOUSE1 +attack\n"
           "bind MOUSE2 +zoom\nbind MWHEELUP weapnext\nbind MWHEELDOWN weapprev\nbind TAB +scores\n"
           "bind e +button2\n";
    for (int i = 1; i <= 9; i++) out << "bind " << i << " \"weapon " << i << "\"\n";
    if (!look.empty()) {
        if (mode != 1 || !qr::AppearanceCatalog::valid(look)) throw Fault("APPEARANCE_INVALID");
        out << "set model " << look << "\nset headmodel " << look << "\n";
    }
    if (mode == 2) out << "set model relay/default\nset headmodel relay/default\nset bot_nochat 1\n";
    if (mode == 3) out << "set com_blood 0\nset model sarge/default\nset headmodel sarge/default\nset bot_nochat 1\n";
    out << options;
    if (!rules.bots.empty()) {
        out << "set g_gametype " << rules.rule << "\nset fraglimit " << rules.frags
            << "\nset timelimit " << rules.minutes << "\nset capturelimit " << rules.captures
            << "\nset g_doWarmup " << (rules.warmup != 0) << "\nset g_warmup " << rules.warmup
            << "\nset g_friendlyFire " << rules.friendly << "\nset sv_maxclients "
            << (rules.bots.size() + 1 + rules.open) << "\n";
        if (rules.team) out << "set g_localTeamPref " << (rules.team == 1 ? "red" : "blue") << "\n";
    }
    out.close();
    if (!out) throw Fault("STATE_WRITE");
}

inline void checked_copy(const fs::path &src, const fs::path &dest, const std::string &hash) {
    qr::verify_file(src, hash);
    if (!CopyFileW(src.c_str(), dest.c_str(), TRUE)) throw Fault("STATE_WRITE");
    qr::verify_file(dest, hash);
}

struct Campaign {
    fs::path selection;
    std::string verified;
    std::vector<qr::Stage> stages;
    qr::Roster roster;
    qr::input_detail::pk3::Previews previews;
    // Private comparison strings only. Never exposed to the UI or executed.
    std::vector<std::string> characters;
    std::map<std::string, std::string> opponents;
};
inline Campaign campaign;
inline std::future<Campaign> scanning;
inline bool scanning_roster = false;

struct CancellationScope {
    CancellationScope() { qr::cancel_flag = &cancelled; }
    ~CancellationScope() { qr::cancel_flag = nullptr; }
};

// Content v1. The owner thread alone may adopt a completed check. A worker
// receives copies, never a reference into the UI or the active selections.
struct ContentChoice {
    int mode = 0;
    fs::path folder;
    std::string verified;
};
inline std::future<ContentChoice> checking;
inline std::future<qr::peer::Identity> checking_lan;
inline ContentChoice candidate;
inline std::array<ContentChoice, 4> selected_content;

inline ContentChoice source_for(int mode, const fs::path &folder) {
    if (mode < 1 || mode > 3 || (mode == 2 && !folder.empty())) throw Fault("INPUT_MODE");
    if (folder.empty() && selected_content[mode].mode == mode) return selected_content[mode];
    return {mode, folder, {}};
}

inline qr::peer::Identity check_lan(fs::path root, ContentChoice source, int rule, std::string map) {
    CancellationScope cancel;
    return qr::peer::local_identity(install(), runtime_hashes, root, source.mode, rule, std::move(map),
                                    source.folder, source.verified);
}

inline ContentChoice check_content(fs::path root, ContentChoice source) {
    CancellationScope cancel;
    qr::safe_root(root);
    try { check_runtime(install(), source.mode, runtime_hashes, true); }
    catch (const Fault &error) {
        if (std::string(error.what()) == "CANCELLED") throw;
        throw Fault("RUNTIME_INVALID");
    }
    if (source.mode != 2) {
        // Supplying pending keeps this read-only even for a newly chosen
        // directory. Only an accepted match may publish a new installation.
        std::string pending, verified;
        auto files = qr::inputs(root, source.mode, source.folder, &pending, &verified);
        if (!source.verified.empty() && source.verified != verified) throw Fault("INPUT_CHANGED");
        if (source.mode == 1) legacy(files.front().parent_path().parent_path());
        else for (const auto &file : files) legacy(file);
        source.verified = std::move(verified);
    }
    qr::check_cancel();
    return source;
}

// The same highest-priority-first walk drives the menu and match validation.
// No virtual name becomes a path. Only the menu needs animation data.
inline qr::AppearanceCatalog scan_looks(const std::vector<fs::path> &files, bool with_pose = false) {
    qr::AppearanceCatalog result(with_pose);
    qr::input_detail::pk3::Selection limits{false};
    for (auto it = files.rbegin(); it != files.rend(); ++it) {
        qr::check_cancel();
        qr::input_detail::Reader reader(*it);
        qr::input_detail::pk3::validate(reader, limits, nullptr, false, nullptr, &result);
    }
    result.finish();
    return result;
}

inline qr::AppearanceCatalog load_looks(fs::path root, ContentChoice source) {
    CancellationScope cancel;
    std::string pending, verified;
    auto files = qr::inputs(root, 1, source.folder, &pending, &verified);
    if (!source.verified.empty() && source.verified != verified) throw Fault("INPUT_CHANGED");
    return scan_looks(files, true);
}

inline std::future<qr::AppearanceCatalog> looking;
inline qr::AppearanceCatalog looks;
inline std::string selected_look;

inline Campaign load_catalog(fs::path state, ContentChoice source, bool with_bots) {
    CancellationScope cancel;
    Campaign book;
    book.selection = source.folder;
    std::string pending;
    auto files = qr::inputs(state, 1, source.folder, &pending, &book.verified);
    if (!source.verified.empty() && book.verified != source.verified) throw Fault("INPUT_CHANGED");
    qr::input_detail::pk3::Scripts scripts;
    qr::input_detail::pk3::Selection limits{false};
    for (auto it = files.rbegin(); it != files.rend(); ++it) {
        qr::input_detail::Reader reader(*it);
        qr::input_detail::pk3::validate(reader, limits, &scripts, true, &book.previews);
    }
    std::vector<std::string> texts, bots;
    for (const auto &[name, text] : scripts) {
        if (name == "scripts/arenas.txt") texts.push_back(text);
        if (name == "scripts/bots.txt") bots.push_back(text);
    }
    for (const auto &[name, text] : scripts) {
        if (name.substr(name.size()-6) == ".arena") texts.push_back(text);
        if (name.substr(name.size()-4) == ".bot") bots.push_back(text);
    }
    try {
        if (with_bots) book.roster = qr::roster(texts, bots);
        else book.stages = qr::catalog(texts);
        std::set<std::string> identities;
        qr::catalog_detail::each_record(bots, [&](qr::catalog_detail::Fields fields) {
            const auto ai = fields["aifile"];
            const auto name = fields["name"];
            qr::catalog_detail::require(!ai.empty() && ai.size() < 64 && qr::catalog_detail::identifier(name));
            if (with_bots) book.characters.emplace_back(ai);
            else {
                qr::catalog_detail::require(identities.insert(qr::catalog_detail::lower(ai)).second);
                qr::catalog_detail::require(book.opponents.emplace(qr::catalog_detail::lower(name), ai).second);
            }
        });
        for (const auto &stage : book.stages)
            for (const auto &name : stage.opponents)
                qr::catalog_detail::require(book.opponents.count(qr::catalog_detail::lower(name)) == 1);
    } catch (const std::invalid_argument &) {
        throw Fault(with_bots ? "ROSTER_INVALID" : "CATALOG_INVALID");
    }
    return book;
}

inline std::string catalog_reply() {
    // All strings were limited to printable ASCII by the descriptor parser.
    std::ostringstream s;
    s << "CATALOG [";
    for (size_t i = 0; i < campaign.stages.size(); ++i) {
        auto &v = campaign.stages[i];
        if (i) s << ',';
        s << "{\"index\":" << i << ",\"map\":" << std::quoted(v.map)
          << ",\"title\":" << std::quoted(v.title) << ",\"fraglimit\":" << v.fraglimit
          << ",\"timelimit\":" << v.timelimit << ",\"opponents\":[";
        for (size_t j = 0; j < v.opponents.size(); ++j) {
            if (j) s << ',';
            s << std::quoted(v.opponents[j]);
        }
        s << "]}";
    }
    return s.str() + "]";
}

inline std::string roster_reply() {
    std::ostringstream s;
    s << "ROSTER {\"arenas\":[";
    const auto &list = campaign.roster;
    for (size_t i = 0; i < list.arenas.size(); ++i) {
        const auto &item = list.arenas[i];
        if (i) s << ',';
        s << "{\"map\":" << std::quoted(item.map) << ",\"title\":" << std::quoted(item.title)
          << ",\"modes\":" << item.modes << '}';
    }
    s << "],\"bots\":[";
    for (size_t i = 0; i < list.bots.size(); ++i) {
        if (i) s << ',';
        s << std::quoted(list.bots[i]);
    }
    return s.str() + "]}";
}

inline bool skirmish_rules() {
    if (!game || game->rules.bots.empty()) return true;
    const auto &r = game->rules;
    const auto &info = *reinterpret_cast<const QRCampaignBus *>(game->data);
    const auto count = static_cast<LONG>(r.bots.size());
    // The first accepted lineup must match the launch request. The game
    // can retain a switch or rotate a duelist on an automatic restart.
    const LONG epoch = info.base.epoch;
    const bool later = game->skirmish_epoch > 0 && epoch > game->skirmish_epoch;
    if (epoch < game->skirmish_epoch || !qr_side_code(epoch, r.rule, info.player_team) ||
        (!later && info.player_team != r.team)) return false;
    const auto &controls = *reinterpret_cast<const QRDesktopBus *>(game->data);
    const bool edited = game->skirmish_epoch > 0 && controls.lineup_revision > 1;
    const LONG expected = edited ? info.count : count;
    if (expected < 1 || expected >= info.slots) return false;
    return info.rules == r.rule && info.frags == r.frags && info.minutes == r.minutes &&
           info.captures == r.captures && info.warmup == r.warmup && info.friendly == r.friendly &&
           info.slots == 1 + r.open + count && info.bot_count == expected &&
           !info.map[sizeof(info.map)-1] && qr::catalog_detail::lower(info.map) ==
               qr::catalog_detail::lower(campaign.roster.arenas.at(r.arena).map);
}

// The VM staggers bot spawns. Accept the first playable frame immediately,
// but require a complete, verified roster before crediting any result.
inline bool campaign_rules(bool require_roster = true) {
    if (!game || game->stage < 0) return true;
    if (static_cast<size_t>(game->stage) >= campaign.stages.size()) return false;
    const auto &expected = campaign.stages[game->stage];
    auto *session = reinterpret_cast<QRCampaignBus *>(game->data);
    if ((require_roster || game->accepted_epoch) && (!game->accepted_epoch ||
        game->accepted_epoch != session->base.epoch)) return false;
    if (session->rejected || session->player_team != 0 || session->count < 1 ||
        static_cast<size_t>(session->count) != expected.opponents.size()) return false;
    if (require_roster && InterlockedCompareExchange(&session->bot_count, 0, 0) != session->count) return false;
    return session->rules == 2 && session->skill == game->skill &&
           session->frags == expected.fraglimit && session->minutes == expected.timelimit &&
           session->map[sizeof(session->map) - 1] == 0 &&
           qr::catalog_detail::lower(session->map) == qr::catalog_detail::lower(expected.map);
}

// SERVER_INFO v1. The owner thread borrows the active mapping only for this
// call. The child clears connected and advances epoch before replacing rules.
inline std::string server_info(const QRBus *bus) {
    constexpr auto unavailable = "SERVER_UNAVAILABLE";
    if (!game || !bus || game->data != bus || bus->magic != QR_MAGIC ||
        game->mode < 1 || game->mode > 3) return unavailable;
    const auto &controls = *reinterpret_cast<const QRDesktopBus *>(bus);
    const auto &info = controls.campaign;
    const LONG epoch = bus->epoch;
    const auto active = [&] {
        return game->live() && !bus->shutdown && bus->connected == 1 && bus->displayed > 0 &&
               !info.rejected && bus->epoch == epoch;
    };
    if (controls.version != QR_DESKTOP_CONTROLS || epoch <= 0 || !active()) return unavailable;
    std::atomic_thread_fence(std::memory_order_acquire);

    const bool single = game->stage >= 0;
    const bool custom = !game->rules.bots.empty();
    const bool observed = single || custom;
    std::string_view map = launch_defaults::maps[game->mode];
    if (observed && game->mode != 1) return unavailable;
    if (single) {
        if (custom || !campaign_rules(false) || info.slots <= info.count || info.slots > 64 ||
            info.skill < 1 || info.skill > 5) return unavailable;
        // Report scheduled opponents while the VM staggers their spawns.
        map = campaign.stages[game->stage].map;
    } else if (custom) {
        const auto index = static_cast<size_t>(game->rules.arena);
        if (index >= campaign.roster.arenas.size() || !skirmish_rules() ||
            info.bot_count != info.count) return unavailable;
        map = campaign.roster.arenas[index].map;
    }
    // Only the validated catalog spelling or a built-in identifier may leave
    // the adapter. Quick matches publish no observed rules or roster.
    if (!(custom ? qr::catalog_detail::skirmish_map(map) : qr::catalog_detail::identifier(map)))
        return unavailable;
    std::ostringstream s;
    s.imbue(std::locale::classic());
    s << "SERVER 1 " << epoch << (single ? " campaign " : custom ? " skirmish " : " quick ")
      << map << ' ' << (observed ? info.rules : launch_defaults::rule)
      << ' ' << (observed ? info.frags : launch_defaults::frags)
      << ' ' << (observed ? info.minutes : launch_defaults::minutes)
      << ' ' << (custom ? info.captures : 0)
      << ' ' << (observed ? info.slots : launch_defaults::slots)
      << ' ' << (single ? info.count : custom ? info.bot_count : 0)
      << ' ' << (single ? info.skill : 0) << ' ' << (custom ? info.friendly : 0);
    std::atomic_thread_fence(std::memory_order_acq_rel);
    if (!s || !active()) return unavailable;
    return s.str();
}

// Owner thread only. Bind the first displayed campaign frame to this
// server epoch even when its installation can be committed immediately.
inline bool accept_campaign_frame() {
    if (!game || game->stage < 0) return true;
    const LONG epoch = game->data->epoch;
    if (!epoch || !campaign_rules(false)) return false;
    game->accepted_epoch = epoch;
    game->pending_selection = !campaign_rules();
    return true;
}

inline std::string standings(bool finish) {
    if (!game || game->stage < 0) return "RESULT_UNAVAILABLE";
    auto *session = reinterpret_cast<QRCampaignBus *>(game->data);
    // Linearize abandonment against result publication. The mapping stays
    // valid until STOP, including when a child exits after publishing.
    LONG ready = InterlockedCompareExchange(&session->result_ready, finish ? -2 : 0, 0);
    if (!ready || ready == -2) return "PLAYING";
    QRStandings board{};
    if (ready != 1 || session->result_epoch != game->data->epoch ||
        !campaign_rules() || !qr_standings_parse(session->postgame, &board) ||
        !qr_standings_match(&board, session->player, static_cast<int>(
            campaign.stages[game->stage].opponents.size()))) return "RESULT_INVALID";
    std::ostringstream s;
    s << "RESULT {\"index\":" << game->stage << ",\"skill\":" << game->skill
      << ",\"activity\":" << (session->base.shots && session->base.human_moved &&
           session->base.bot_moved && !session->base.wrong && !session->base.overflow ? "true" : "false")
      << ",\"respawn\":" << (session->base.respawn_player ? "true" : "false")
      << ",\"rank\":" << board.rank << ",\"score\":" << board.score << ",\"awards\":[";
    for (int i = 0; i < 6; ++i) {
        if (i) s << ',';
        s << board.awards[i];
    }
    // Resolve only against the verified stage catalog. No userinfo crosses
    // this boundary, and score ordering is independent of slot assignment.
    const auto &opponents = campaign.stages[game->stage].opponents;
    const auto &controls = *reinterpret_cast<const QRDesktopBus *>(game->data);
    s << "],\"board\":[";
    for (int i = 0; i < board.count; ++i) {
        if (i) s << ',';
        s << "{\"place\":" << board.places[i] << ",\"score\":" << board.scores[i]
          << ",\"slot\":" << board.slots[i] << ",\"player\":" << (board.slots[i] == board.player ? "true" : "false");
        const int index = qr_standings_opponent(&board, controls.opponent_by_slot, i);
        if (index >= 0 && static_cast<size_t>(index) < opponents.size())
            s << ",\"opponent\":" << std::quoted(opponents[index]);
        s << '}';
    }
    return s.str() + "]}";
}

struct StageRequest {
    int index = -1, skill = 0;
    bool path_view = false;
    bool raster_sr = false;
    std::string map, verified, player, setup, look;
    std::string output, demo_id;
    LONG demo_target = 0, demo_rate = 4;
    qr::Skirmish rules{};
    std::vector<std::string> names, characters;
};

// The caller validates the input directory and catalog selection before launch.
// Fresh match homes use the engine's enabled sound default. Reserve the startup
// slot for full-size textures before the renderer registers its first image.
inline std::wstring launch_command(const std::wstring &base, int mode, const StageRequest &stage, int protocol) {
    if (mode < 1 || mode > 3) throw Fault("INPUT_MODE");
    // A wide working directory and relative private paths keep ANSI engine names short.
    std::wstring cmd = L".\\ioquake3.exe +set fs_basepath \"" + base +
        L"\" +set fs_homepath home +set net_enabled 0 +set cl_motd 0 +set cl_allowDownload 0"
        L" +set sv_allowDownload 0 +set sv_public 0 +set com_introplayed 1 +set r_fullscreen 0"
        L" +set r_mode -1 +set r_customWidth 960 +set r_customHeight 540 +set r_ignorehwgamma 1"
        L" +set r_swapInterval 0 +set cl_renderer opengl1 +set r_picmip 0"
        L" +set vm_game 2 +set vm_cgame 2 +set vm_ui 2 +set com_maxfps 85"
        L" +set com_maxfpsUnfocused 85 +set com_maxfpsMinimized 85 +set cl_maxpackets 30"
        L" +set sv_fps 20 +set g_gametype " + std::to_wstring(launch_defaults::rule) +
        L" +set fraglimit " + std::to_wstring(launch_defaults::frags) +
        L" +set sv_maxclients " + std::to_wstring(launch_defaults::slots) +
        L" +set bot_enable 1 +exec local.cfg";
    if (!stage.demo_id.empty()) {
        cmd += protocol == 71 ? L" +demo qrplay.dm_71" : L" +demo qrplay.dm_68";
    } else if (stage.index >= 0) {
        // Only a validated catalog identifier reaches the engine console.
        cmd += L" +set g_spSkill " + std::to_wstring(stage.skill) + L" +spmap " +
               std::wstring(stage.map.begin(), stage.map.end());
    } else if (!stage.rules.bots.empty()) {
        cmd += L" +map " + std::wstring(stage.map.begin(), stage.map.end());
    } else {
        const auto map = launch_defaults::maps[mode];
        cmd += L" +map " + std::wstring(map.begin(), map.end());
    }
    // The initial line uses one of 32 slots. Overflow silently drops the map.
    if (std::count(cmd.begin(), cmd.end(), L'+') > 31) throw Fault("STAGE_INVALID");
    return cmd;
}

inline Game start(int mode, const fs::path &root, const fs::path &selection, const StageRequest &stage) {
    if (mode < 1 || mode > 3) throw Fault("INPUT_MODE");
    const wchar_t *names[] = {L"", L"classic", L"free", L"live"};
    const wchar_t *games[] = {L"", L"baseq3", L"relay", L"local47"};
    auto source = install() / L"runtime" / names[mode];
    qr::safe_root(root);
    const auto hashes = check_runtime(install(), mode, runtime_hashes, false);
    auto session = std::make_unique<Match>();
    session->mode = mode;
    std::vector<fs::path> media;
    const bool single = stage.index >= 0;
    const bool custom = !stage.rules.bots.empty();
    std::string verified;
    if (mode != 2) media = qr::inputs(root, mode, selection, &session->pin, &verified);
    if (!stage.verified.empty() && stage.verified != verified) throw Fault("INPUT_CHANGED");
    if (!stage.look.empty()) {
        if (mode != 1 || !qr::AppearanceCatalog::valid(stage.look)) throw Fault("APPEARANCE_INVALID");
        const auto catalog = scan_looks(media);
        if (std::find(catalog.choices.begin(), catalog.choices.end(), stage.look) == catalog.choices.end())
            throw Fault("APPEARANCE_MISSING");
    }
    if (single || custom) {
        session->rules = stage.rules;
        if (mode != 1 || stage.verified.empty()) throw Fault("INPUT_CHANGED");
        session->stage = stage.index;
        session->skill = stage.skill;
    }
    qr::check_cancel();
    const auto id = random_id();
    auto work = root / names[mode] / (L"arena-"+id);
    fs::create_directory(work.parent_path());
    qr::safe_root(work.parent_path());
    if (!fs::create_directory(work)) throw Fault("STATE_WRITE");
    qr::safe_root(work);
    session->work = work;
    auto home = work / "home" / games[mode];
    fs::create_directories(home);
    settings(home / "local.cfg", mode, stage.rules, stage.player, stage.setup, stage.look);
    session->demo_root = root;
    session->demo_folder = home / "demos";
    // Bind recordings to content and VM support, independent of install
    // paths, player preferences and presentation-only engine updates.
    std::string material = "QR_DEMO_1 " + std::to_string(mode);
    if (mode != 2) material += " " + qr::input_detail::campaign_key(verified);
    if (mode != 1) material += " " + hashes.at(3);
    qr::input_detail::Sha256 sha;
    qr::input_detail::start_hash(sha);
    if (BCryptHashData(sha.hash, reinterpret_cast<PUCHAR>(material.data()),
                       static_cast<ULONG>(material.size()), 0) < 0) throw Fault("HASH_FAILED");
    session->demo_key = qr::input_detail::finish_hash(sha);
    session->replay = !stage.demo_id.empty();
    int protocol = 0;
    if (session->replay) {
        if (single || custom || !fs::create_directory(session->demo_folder)) throw Fault("DEMO_INVALID");
        protocol = demos::prepare(root, mode, session->demo_key, stage.demo_id, session->demo_folder, &session->demo_lock);
    }
    const wchar_t *files[] = {L"ioquake3.exe", L"renderer_opengl1.dll", L"SDL2.dll"};
    for (int i = 0; i < 3; i++) checked_copy(source/files[i], work/files[i], hashes[i]);
    std::wstring base = L"inputs";
    if (mode == 1) {
        if (media.size() != 9) throw Fault("INPUT_LAYOUT");
        base = legacy(media.front().parent_path().parent_path());
    } else {
        auto folder = work / L"inputs" / games[mode];
        fs::create_directories(folder);
        checked_copy(source/L"support.pk3", folder/(mode == 2 ? L"relay.pk3" : L"rules.pk3"), hashes[3]);
    }
    qr::check_cancel();
    auto name = L"Local\\QRArena"+id;
    session->map_transport(name, stage.path_view);
    // Optional CPU correlation only. A missing section never changes play.
    // The launcher grants this to a diagnostic run before any session starts.
    const char *timing = std::getenv("QR_FRAME_TIMING");
    if (timing && !std::strcmp(timing, "1") && !session->replay) {
        const std::string key(name.begin(), name.end());
        session->frames = qr_cpu_section(key.c_str(), &session->timing_handle, 0);
    }
    auto &controls = *reinterpret_cast<QRDesktopBus *>(session->data);
    if (custom) controls.lineup_revision = 1;
    if (session->replay) {
        controls.playback = 1;
        controls.demo_target = stage.demo_target;
        controls.demo_rate = stage.demo_rate;
        controls.demo_ms = -1;
    }
    if (stage.output.size() >= sizeof(controls.output)) throw Fault("SOUND_DEVICE");
    std::memcpy(controls.output, stage.output.c_str(), stage.output.size() + 1);
    if (single || custom) {
        auto &info = controls.campaign;
        const char *invalid = single ? "STAGE_INVALID" : "SKIRMISH_INVALID";
        if (stage.names.empty() || stage.names.size() > (single ? 7u : 11u) ||
            stage.characters.size() != stage.names.size() || (single ? custom : stage.names.size() != stage.rules.bots.size()))
            throw Fault(invalid);
        info.count = static_cast<LONG>(stage.names.size());
        info.local_team = single ? 0 : stage.rules.team;
        for (size_t i = 0; i < stage.names.size(); ++i) {
            if (!qr::catalog_detail::identifier(stage.names[i]) || stage.characters[i].empty() ||
                stage.characters[i].size() >= 64) throw Fault(invalid);
            std::memcpy(info.bots[i].character, stage.characters[i].c_str(), stage.characters[i].size()+1);
            std::memcpy(info.bots[i].name, stage.names[i].c_str(), stage.names[i].size() + 1);
            info.bots[i].skill = single ? stage.skill : stage.rules.bots[i].skill;
            info.bots[i].team = single ? 0 : stage.rules.bots[i].team;
        }
    }
    wchar_t win[32768];
    DWORD length = GetWindowsDirectoryW(win, 32768);
    if (!length || length >= 32768) throw Fault("APP_PATH");
    std::map<std::wstring, std::wstring> vars = {
        {L"APPDATA", work}, {L"LOCALAPPDATA", work}, {L"PATH", fs::path(win)/L"System32"},
        {L"QR_DESKTOP", L"1"}, {L"QR_LOG", L"engine.txt"}, {L"QR_SESSION", name}, {L"SYSTEMROOT", win},
        {L"TEMP", work}, {L"TMP", work}, {L"USERPROFILE", work}, {L"WINDIR", win},
        {L"__GL_SHADER_DISK_CACHE_PATH", work}};
    if (mode == 3) {
        if (media.size() != 2) throw Fault("INPUT_LAYOUT");
        vars[L"QR_MEDIA_0"] = legacy(media[0]);
        vars[L"QR_MEDIA_1"] = legacy(media[1]);
    }
    if (single) vars[L"QR_CAMPAIGN"] = L"2";
    if (custom) vars[L"QR_SKIRMISH"] = L"1";
    if (session->replay) vars[L"QR_DEMO_PLAY"] = L"1";
    if (session->frames) vars[L"QR_FRAME_TIMING"] = L"1";
    if (session->world) {
        vars[L"QR_DESKTOP_WORLD"] = L"1";
        vars[L"QR_PATH_VIEW"] = L"1";
    } else if (stage.raster_sr) {
        vars[L"QR_RASTER_SR"] = L"1";
    }
    std::wstring env;
    for (const auto &item : vars) {
        env += item.first + L"=" + item.second;
        env.push_back(0);
    }
    auto cmd = launch_command(base, mode, stage, protocol);
    session->job = CreateJobObjectW(nullptr, nullptr);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION policy{};
    policy.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!session->job || !SetInformationJobObject(session->job, JobObjectExtendedLimitInformation,
                                                   &policy, sizeof(policy))) throw Fault("ENGINE_JOB");
    STARTUPINFOW si{};
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESHOWWINDOW;
    si.wShowWindow = SW_HIDE;
    PROCESS_INFORMATION process{};
    qr::check_cancel();
    if (!CreateProcessW((work/files[0]).c_str(), cmd.data(), nullptr, nullptr, FALSE,
                        CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED,
                        env.data(), work.c_str(), &si, &process)) throw Fault("ENGINE_START");
    session->process = process.hProcess;
    bool ok = AssignProcessToJobObject(session->job, session->process) &&
              ResumeThread(process.hThread) != static_cast<DWORD>(-1);
    CloseHandle(process.hThread);
    if (!ok) {
        TerminateProcess(process.hProcess, 1);
        throw Fault("ENGINE_JOB");
    }
    qr::check_cancel();
    return session;
}

inline Game prepare(int mode, fs::path root, fs::path selection, StageRequest stage) {
    CancellationScope cancel;
    return start(mode, root, selection, stage);
}
} // namespace desktop
