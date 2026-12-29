// SPDX-License-Identifier: GPL-2.0-or-later
// Local Godot frame receiver, Windows x64, stock 4.8 ABI.
#include <chrono>
#include <cstdio>
#include <cstring>
#include <thread>
#include "gdextension_interface.h"
#include "native_bus.h"
#include <timeapi.h>
#define QR_WORLD_TRANSPORT
#include "world_bus.h"
#ifdef QR_DESKTOP
#include <algorithm>
#include <array>
#include <charconv>
#include <cstdint>
#include <cwchar>
#include <set>
#include <string_view>
#include <utility>
#include "desktop.hpp"
#include "lan_exchange.hpp"
#include "sound_session.hpp"
#endif
namespace {
GDExtensionInterfaceGetProcAddress lookup;
GDExtensionClassLibraryPtr library;
std::thread::id owner;
QRBus *bus;
#ifdef QR_DESKTOP
// Borrow only on the owner thread. STOP detaches the bus before passing
// the whole match, including its world section, to the shutdown worker.
QRWorld *attached_world() {
    return bus && desktop::game && desktop::game->data == bus ? desktop::game->world : nullptr;
}
#else
QRWorld *world;
HANDLE world_handle;
#endif
unsigned last;
template<class T> T api(const char *s) {return reinterpret_cast<T>(lookup(s));}
struct Name {
    void *p;
    explicit Name(const char *s) {api<GDExtensionInterfaceStringNameNewWithLatin1Chars>(
        "string_name_new_with_latin1_chars")(&p,s,false);}
    ~Name() {api<GDExtensionInterfaceVariantGetPtrDestructor>("variant_get_ptr_destructor")(
        GDEXTENSION_VARIANT_TYPE_STRING_NAME)(&p);}
};
// Borrow source bytes only for this call. On success Godot owns the copy.
bool copy_bytes(GDExtensionConstVariantPtr seed, GDExtensionVariantPtr result,
                const unsigned char *data, unsigned length) {
    auto nil=api<GDExtensionInterfaceVariantNewNil>("variant_new_nil");
    auto type=api<GDExtensionInterfaceVariantGetType>("variant_get_type");
    constexpr auto bytes=GDEXTENSION_VARIANT_TYPE_PACKED_BYTE_ARRAY;
    api<GDExtensionInterfaceVariantNewCopy>("variant_new_copy")(result,seed);
    Name resize("resize");
    alignas(16) unsigned char arg[64]{},outcome[64]{};
    int64_t want=length;
    auto encode=api<GDExtensionInterfaceGetVariantFromTypeConstructor>("get_variant_from_type_constructor");
    encode(GDEXTENSION_VARIANT_TYPE_INT)(arg,&want);
    GDExtensionConstVariantPtr a[1]={arg};
    GDExtensionCallError e{};
    auto call=api<GDExtensionInterfaceVariantCall>("variant_call");
    call(result,&resize.p,a,1,outcome,&e);
    auto destroy=api<GDExtensionInterfaceVariantDestroy>("variant_destroy");
    destroy(arg);destroy(outcome);
    Name size("size");
    call(result,&size.p,nullptr,0,outcome,&e);
    int64_t actual=0;
    if(e.error==GDEXTENSION_CALL_OK && type(outcome)==GDEXTENSION_VARIANT_TYPE_INT)
        api<GDExtensionInterfaceGetVariantToTypeConstructor>("get_variant_to_type_constructor")(
            GDEXTENSION_VARIANT_TYPE_INT)(&actual,outcome);
    destroy(outcome);
    bool ok=false;
    if(actual==want) {
        void *array=api<GDExtensionInterfaceGetVariantGetInternalPtrFunc>("variant_get_ptr_internal_getter")(bytes)(result);
        auto dst=api<GDExtensionInterfacePackedByteArrayOperatorIndex>("packed_byte_array_operator_index")(array,0);
        if(dst){memcpy(dst,data,length);ok=true;}
    }
    if(!ok){destroy(result);nil(result);}
    return ok;
}

void receive(void *,GDExtensionClassInstancePtr,const GDExtensionConstVariantPtr *args,
             GDExtensionInt n,GDExtensionVariantPtr result,GDExtensionCallError *error) {
    auto nil=api<GDExtensionInterfaceVariantNewNil>("variant_new_nil");
    auto type=api<GDExtensionInterfaceVariantGetType>("variant_get_type");
    constexpr auto bytes=GDEXTENSION_VARIANT_TYPE_PACKED_BYTE_ARRAY;
    error->error=GDEXTENSION_CALL_OK;
    if (std::this_thread::get_id()!=owner || !bus || (n!=1 && n!=2) || type(args[0])!=bytes) {
        nil(result); return;
    }
    const unsigned char *data=nullptr;
    unsigned length=0;
    QRSlot *acquired=nullptr;
    if(n==2) {
        if(type(args[1])!=GDEXTENSION_VARIANT_TYPE_INT) {nil(result);return;}
        GDExtensionInt id=0;
        api<GDExtensionInterfaceGetVariantToTypeConstructor>("get_variant_to_type_constructor")(
            GDEXTENSION_VARIANT_TYPE_INT)(&id,const_cast<void *>(args[1]));
#ifdef QR_DESKTOP
        QRWorld *world = id < 0 ? attached_world() : nullptr;
#endif
        // Retire a copied generation using a selector below the signed 32-bit range.
        if (id < -4294967296LL && id >= -4294967296LL - 2147483647LL) {
            qr_world_retire(world, (uint32_t)(-4294967296LL - id));
            nil(result);
            return;
        }
        // A negative generation selects one complete static world. Busy or
        // stale returns nil. A rejected generation returns empty bytes.
        if (id < 0 && world && bus->connected && id == -(int64_t)bus->epoch) {
            volatile LONG *state = qr_world_state(world);
            LONG old = InterlockedCompareExchange(state, 0, 0);
            if ((old != 2 && old != -1) || InterlockedCompareExchange(state, 3, old) != old) {
                nil(result); return;
            }
            if (world->generation != (uint32_t)-id) nil(result);
            else if (old == -1 || world->version != QR_WORLD_VERSION ||
                     !world->triangles || world->triangles > QR_WORLD_TRIANGLES ||
                     !world->materials || world->materials > QR_WORLD_MATERIALS)
                api<GDExtensionInterfaceVariantNewCopy>("variant_new_copy")(result,args[0]);
            else if(copy_bytes(args[0],result,reinterpret_cast<const unsigned char *>(world),
                              QR_WORLD_PREFIX + world->triangles * 120u)) old = 4;
            InterlockedExchange(state,old);
            return;
        }
        if(id<=0 || id>=QR_TEXTURES){nil(result);return;}
        auto &t=bus->textures[id];
        length=InterlockedCompareExchange(&t.size,0,0);
        if(length<20 || length>QR_POOL || t.start>QR_POOL-length){nil(result);return;}
        data=bus->pool+t.start;
    } else {
        for(auto &slot:bus->slots) {
            if(InterlockedCompareExchange(&slot.state,3,2)!=2) continue;
            if(slot.number<=last || slot.length<64 || slot.length>QR_BLOCK) {InterlockedExchange(&slot.state,0);continue;}
            acquired=&slot;
            data=slot.data;length=slot.length;
            break;
        }
    }
    if(!data) {nil(result);return;}
    const bool ok=copy_bytes(args[0],result,data,length);
    if(acquired){
#ifdef QR_DESKTOP
        if (auto *match = desktop::game.get(); match && match->data == bus && match->frames) {
            // Both the scene and timing slot still belong to this reader.
            qr_cpu_read(&match->reader, match->frames, bus, ok ? unsigned(acquired - bus->slots) : 2u);
        }
#endif
        if(ok){last=acquired->number;InterlockedIncrement(&bus->displayed);}
        InterlockedExchange(&acquired->state,0);
    }
}

void send_event(void *,GDExtensionClassInstancePtr,const GDExtensionConstVariantPtr *args,
                GDExtensionInt n,GDExtensionVariantPtr result,GDExtensionCallError *error) {
    api<GDExtensionInterfaceVariantNewNil>("variant_new_nil")(result);
    error->error=GDEXTENSION_CALL_OK;
    if (std::this_thread::get_id()!=owner || !bus || n!=3) {
        error->error=GDEXTENSION_CALL_ERROR_INVALID_METHOD;
        return;
    }
#ifdef QR_DESKTOP
    if (desktop::game && desktop::game->replay) return;
    const auto *match = desktop::game.get();
    auto *timing = match && match->data == bus && match->frames ? &match->frames->desktop_input : nullptr;
#else
    auto *timing = qr_timing;
#endif
    const uint64_t ingress=timing ? qr_input_stamp_us() : 0;
    const DWORD stamp=qr_stamp();
    auto type=api<GDExtensionInterfaceVariantGetType>("variant_get_type");
    auto decode=api<GDExtensionInterfaceGetVariantToTypeConstructor>(
        "get_variant_to_type_constructor")(GDEXTENSION_VARIANT_TYPE_INT);
    GDExtensionInt words[3]{};
    for (unsigned i=0;i<3;i++) {
        if (type(args[i])!=GDEXTENSION_VARIANT_TYPE_INT) {InterlockedIncrement(&bus->wrong);return;}
        decode(words+i,const_cast<void *>(args[i]));
        if (words[i]<-32768 || words[i]>32767) {InterlockedIncrement(&bus->wrong);return;}
    }
    LONG index=bus->write;
    if ((index+1)%512==InterlockedCompareExchange(&bus->read,0,0)) {
        InterlockedIncrement(&bus->overflow);
        return;
    }
    auto &ev=bus->events[index];
    ev.stamp=stamp;ev.kind=(uint32_t)words[0];ev.a=(int32_t)words[1];ev.b=(int32_t)words[2];
    if (timing) qr_input_publish(timing,(unsigned)index,ingress);
    InterlockedExchange(&bus->write,(index+1)%512);
}
#ifdef QR_DESKTOP
// Accept only a numeric index into the latest completed catalog. No path,
// map name or caller buffer address crosses the boundary as a selector.
void preview(void *, GDExtensionClassInstancePtr, const GDExtensionConstVariantPtr *args,
             GDExtensionInt n, GDExtensionVariantPtr result, GDExtensionCallError *error) {
    using namespace desktop;
    auto nil = api<GDExtensionInterfaceVariantNewNil>("variant_new_nil");
    auto type = api<GDExtensionInterfaceVariantGetType>("variant_get_type");
    error->error = GDEXTENSION_CALL_OK;
    if (std::this_thread::get_id() != owner || n != 3 || game || preparing.valid() ||
        looking.valid() || checking.valid() || checking_lan.valid() || scanning.valid() || stopping.valid() || type(args[0]) != GDEXTENSION_VARIANT_TYPE_PACKED_BYTE_ARRAY ||
        type(args[1]) != GDEXTENSION_VARIANT_TYPE_INT || type(args[2]) != GDEXTENSION_VARIANT_TYPE_INT) {
        nil(result);
        return;
    }
    auto decode = api<GDExtensionInterfaceGetVariantToTypeConstructor>(
        "get_variant_to_type_constructor")(GDEXTENSION_VARIANT_TYPE_INT);
    GDExtensionInt menu = 0, index = 0;
    decode(&menu, const_cast<void *>(args[1]));
    decode(&index, const_cast<void *>(args[2]));
    // Appearance v2. Selectors identify parts within a verified menu snapshot.
    if (menu >= 2 && menu <= 138) {
        const std::string *data = nullptr;
        if (index >= 0 && size_t(index) < looks.choices.size())
            data = menu == 2 ? looks.portrait(size_t(index)) : looks.pose(size_t(index), size_t(menu - 3));
        if (data && !data->empty())
            copy_bytes(args[0], result, reinterpret_cast<const unsigned char *>(data->data()),
                       static_cast<unsigned>(data->size()));
        else nil(result);
        return;
    }
    if (menu != int(scanning_roster) || index < 0 ||
        size_t(index) >= (scanning_roster ? campaign.roster.arenas.size() : campaign.stages.size())) {
        nil(result);
        return;
    }
    const auto &map = scanning_roster ? campaign.roster.arenas[index].map : campaign.stages[index].map;
    const auto *image = campaign.previews.find(map);
    if (!image) {
        nil(result);
        return;
    }
    copy_bytes(args[0], result, reinterpret_cast<const unsigned char *>(image->data()),
               static_cast<unsigned>(image->size()));
}

// Owner thread only. ACCEPT has observed a connected, displayed frame.
// Campaign bots can still be joining. Keep the draft private until this
// same simulation epoch has supplied a verified roster.
void publish_selection() {
    using namespace desktop;
    if (!game->pin.empty()) {
        qr::commit_pin(state, game->mode, game->pin);
        game->pin.clear();
        if (game->stage >= 0 || !game->rules.bots.empty()) campaign.selection.clear();
    }
    selected_content.at(game->mode) = {};
    game->pending_selection = false;
}

// Validate the acknowledged hold against the producer, even before the
// desktop has consumed a frame from a replacement map.
static bool match_hold(QRDesktopBus &controls, LONG expected) {
    auto &source = controls.campaign.base;
    return controls.version == QR_DESKTOP_CONTROLS && expected > 0 && source.connected == 1 &&
           source.magic == QR_MAGIC && !source.shutdown && !controls.campaign.rejected && source.displayed > 0 &&
           InterlockedCompareExchange(&controls.pause_request, 0, 0) == 1 &&
           InterlockedCompareExchange(&controls.pause_applied, 0, 0) == 1 &&
           InterlockedCompareExchange(&source.epoch, 0, 0) == expected;
}

// The desktop main thread owns the catalog and is the only request writer.
// Resolve names here. The menu exchanges only decimal selections, never VM text.
static std::string lineup_control(QRDesktopBus &controls, int rule, const std::string &request) {
    auto &info = controls.campaign;
    const auto &names = desktop::campaign.roster.bots;
    const auto &characters = desktop::campaign.characters;
    const LONG epoch = info.base.epoch;
    if (!match_hold(controls, epoch) || info.rules != rule || names.empty() ||
        names.size() != characters.size() || names.size() > 1024 ||
        InterlockedCompareExchange64(&controls.side_request, 0, 0)) return "BUSY";
    const LONG64 observed = InterlockedCompareExchange64(&controls.side_observed, 0, 0);
    const LONG revision = InterlockedCompareExchange(&controls.lineup_revision, 0, 0);
    if (!observed || revision < 1 || revision >= 2147483647 || info.slots < 2 || info.slots > 12 ||
        info.count < 1 || info.count >= info.slots || info.count != info.bot_count) return "BUSY";
    int side = 0;
    while (side <= 3 && observed != qr_side_code(epoch, rule, side)) ++side;
    if (side > 3) return "BUSY";
    const auto team_ok = [rule](int team) { return rule < 3 ? team == 0 : team == 1 || team == 2; };
    const auto id = std::to_string(epoch);
    const auto context = id + " " + std::to_string(rule) + " " + std::to_string(side) +
                         " " + std::to_string(revision);
    std::string reply = "LINEUP " + context + " " + std::to_string(info.slots - 1) +
                        " " + std::to_string(info.count);
    // The VM identifies each bot by character file, skill and team.
    // Two catalog names for the same tuple cannot be distinguished on
    // slot reuse. Keep identical duplicates but reject ambiguous targets.
    const auto ambiguous = [&](const QRBotSpec &bot, int limit) {
        for (int j = 0; j < limit; ++j) {
            const auto &prior = info.bots[j];
            if (prior.skill == bot.skill && prior.team == bot.team &&
                std::strcmp(prior.name, bot.name) &&
                qr::catalog_detail::lower(prior.character) == qr::catalog_detail::lower(bot.character))
                return true;
        }
        return false;
    };
    int opponents = 0;
    for (int i = 0; i < info.count; ++i) {
        const auto &bot = info.bots[i];
        if (bot.name[48] || bot.character[64] || bot.skill < 1 || bot.skill > 5 || !team_ok(bot.team))
            return "BUSY";
        const auto it = std::find(names.begin(), names.end(), bot.name);
        if (it == names.end() || characters[it - names.begin()] != bot.character || ambiguous(bot, i))
            return "BUSY";
        reply += " " + std::to_string(it - names.begin()) + " " + std::to_string(bot.skill) +
                 " " + std::to_string(bot.team);
        if (bot.team != side) ++opponents;
    }
    const auto current = [&]() {
        return match_hold(controls, epoch) && controls.lineup_revision == revision &&
               InterlockedCompareExchange64(&controls.side_observed, 0, 0) == observed;
    };
    if (request == "LINEUP_STATUS " + id) return current() ? reply : "BUSY";

    int target = -1;
    const auto prefix = "BOT_ADD " + context + " ";
    if (request.compare(0, prefix.size(), prefix) == 0) {
        if (info.count + 1 >= info.slots) return "BUSY";
        int index, skill, team;
        std::istringstream input(request.substr(prefix.size()));
        input.imbue(std::locale::classic());
        if (!(input >> index >> skill >> team) || index < 0 || static_cast<size_t>(index) >= names.size() ||
            skill < 1 || skill > 5 || !team_ok(team) ||
            request != prefix + std::to_string(index) + " " + std::to_string(skill) + " " + std::to_string(team))
            return "BUSY";
        const auto &name = names[index];
        const auto &ai = characters[index];
        if (name.size() > 48 || !qr::catalog_detail::identifier(name) || ai.empty() || ai.size() >= 64)
            return "BUSY";
        auto &bot = controls.addition;
        bot = {};
        std::memcpy(bot.name, name.c_str(), name.size());
        std::memcpy(bot.character, ai.c_str(), ai.size());
        bot.team = team;
        bot.skill = skill;
        if (ambiguous(bot, info.count)) return "BUSY";
    } else {
        for (int i = 0; i < info.count; ++i)
            if (request == "BOT_DROP " + context + " " + std::to_string(i)) target = i;
        if (target < 0 || info.count == 1 ||
            (rule >= 3 && side != 3 && opponents <= int(info.bots[target].team != side))) return "BUSY";
    }
    const LONG64 code = qr_bot_code(epoch, rule, side, target);
    if (!code || !current()) return "BUSY";
    controls.edit_revision = revision;
    return InterlockedCompareExchange64(&controls.side_request, code, 0) ? "BUSY" : "QUEUED";
}

// Only exact, numeric requests from a held skirmish can occupy the single
// slot. A queued command is not evidence that the game changed the roster.
static std::string side_control(QRDesktopBus &controls, int rule, const std::string &request) {
    const LONG epoch = controls.campaign.base.epoch;
    if (!match_hold(controls, epoch) || controls.campaign.rules != rule ||
        InterlockedCompareExchange64(&controls.side_request, 0, 0)) return "BUSY";
    const LONG64 observed = InterlockedCompareExchange64(&controls.side_observed, 0, 0);
    if (!observed) return "BUSY";
    const auto id = std::to_string(epoch);
    for (int current = 0; current <= 3; ++current) {
        if (observed != qr_side_code(epoch, rule, current)) continue;
        if (request == "SIDE_STATUS " + id)
            return "SIDE " + id + " " + std::to_string(rule) + " " + std::to_string(current);
        if (request.compare(0, 5, "ORDER") == 0) {
            if (!qr_order_code(epoch, rule, current, 0) ||
                InterlockedCompareExchange64(&controls.order_team, 0, 0) != observed) return "BUSY";
            const auto context = id + " " + std::to_string(rule) + " " + std::to_string(current);
            if (request == "ORDER_STATUS " + id) return "ORDERS " + context;
            for (int order = 0; order < 8; ++order) {
                const LONG64 code = qr_order_code(epoch, rule, current, order);
                if (!code || request != "ORDER " + context + " " + std::to_string(order)) continue;
                if (!match_hold(controls, epoch) ||
                    InterlockedCompareExchange64(&controls.side_request, code, 0)) return "BUSY";
                return "QUEUED";
            }
            return "BUSY";
        }
        for (int side = 0; side <= 3; ++side) {
            const LONG64 code = qr_side_code(epoch, rule, side);
            if (!code || side == current || request != "SIDE " + id + " " + std::to_string(side)) continue;
            if (!match_hold(controls, epoch) ||
                InterlockedCompareExchange64(&controls.side_request, code, 0)) return "BUSY";
            return "QUEUED";
        }
    }
    return "BUSY";
}

// Owner-thread only. Discard addresses on cancellation and before consuming
// the worker result, including exceptions. Local file checks never bind.
struct PeerPlan {
    qr::peer::Kind role{};
    std::string here, remote;
    unsigned port = 0;
};
PeerPlan peer_plan;
qr::lan::Exchange peer_link;

// Display commands v1. Only the desktop owner thread may enter here.
// Godot supplies normalized rectangles, never Windows names or device IDs.
// Keep a single temporary exclusive mode across matches until explicit release.
namespace screen_mode {
using Mode = std::array<DWORD, 3>;
struct Screens {
    RECT bounds[64]{};
    HMONITOR monitors[64]{};
    unsigned count = 0;
    LONG x = 0, y = 0;
};

BOOL CALLBACK visit(HMONITOR monitor, HDC, LPRECT rect, LPARAM context) {
    auto &list = *reinterpret_cast<Screens *>(context);
    if (!rect || list.count == 64) return FALSE;
    list.x = (std::min)(list.x, rect->left);
    list.y = (std::min)(list.y, rect->top);
    list.bounds[list.count] = *rect;
    list.monitors[list.count++] = monitor;
    return TRUE;
}

struct Display {
    MONITORINFOEXW info{};
    DISPLAY_DEVICEW panel{};
};

bool same(const Display &a, const Display &b) {
    return !std::wcscmp(a.info.szDevice, b.info.szDevice) &&
           !std::wcscmp(a.panel.DeviceID, b.panel.DeviceID);
}

// Reject cloned outputs and disconnected or ambiguous identities. The panel
// interface is an internal hot-plug guard only. It never leaves this process.
bool identify(const wchar_t *name, DISPLAY_DEVICEW &panel) {
    bool found = false;
    for (DWORD i = 0; i < 64; ++i) {
        DISPLAY_DEVICEW device{};
        device.cb = sizeof(device);
        if (!EnumDisplayDevicesW(name, i, &device, EDD_GET_DEVICE_INTERFACE_NAME)) return found;
        if (!(device.StateFlags & DISPLAY_DEVICE_ACTIVE)) continue;
        if (found || !device.DeviceID[0]) return false;
        panel = device;
        found = true;
    }
    return false;
}

bool locate(const DWORD *rect, Display &display) {
    Screens list;
    if (!EnumDisplayMonitors(nullptr, nullptr, visit, reinterpret_cast<LPARAM>(&list))) return false;
    HMONITOR match = nullptr;
    for (unsigned i = 0; i < list.count; ++i) {
        const RECT &r = list.bounds[i];
        if (r.left - std::int64_t(list.x) != rect[0] || r.top - std::int64_t(list.y) != rect[1] ||
            r.right - std::int64_t(r.left) != rect[2] || r.bottom - std::int64_t(r.top) != rect[3]) continue;
        if (match) return false;
        match = list.monitors[i];
    }
    auto &info = display.info;
    info.cbSize = sizeof(info);
    return match && GetMonitorInfoW(match, reinterpret_cast<MONITORINFO *>(&info)) &&
           identify(info.szDevice, display.panel);
}

Mode triple(const DEVMODEW &mode) {
    return {mode.dmPelsWidth, mode.dmPelsHeight, mode.dmDisplayFrequency};
}

bool read(const wchar_t *name, DWORD index, DEVMODEW &mode) {
    mode = {};
    mode.dmSize = sizeof(mode);
    return EnumDisplaySettingsW(name, index, &mode) != FALSE;
}

bool eligible(const DEVMODEW &mode, DWORD orientation) {
    auto [width, height, hz] = triple(mode);
    return width >= 640 && width <= 16384 && height >= 360 && height <= 16384 &&
           hz >= 2 && hz <= 1000 && mode.dmBitsPerPel == 32 &&
           !(mode.dmDisplayFlags & DM_INTERLACED) && mode.dmDisplayOrientation == orientation;
}

struct Lease {
    bool active = false;
    Display display{};
    DEVMODEW original{};
    Mode applied{};
};
Lease lease;
bool busy = false;

bool current(const Display &display, DEVMODEW &actual) {
    DISPLAY_DEVICEW panel{};
    return identify(display.info.szDevice, panel) &&
           !std::wcscmp(panel.DeviceID, display.panel.DeviceID) &&
           read(display.info.szDevice, ENUM_CURRENT_SETTINGS, actual);
}

// No registry writes, topology edits or default-device fallback. Rebuild the
// request for each call so a driver cannot alter the saved desktop mode.
bool change(const Display &display, const Mode &target, DWORD flags) {
    DEVMODEW mode{};
    mode.dmSize = sizeof(mode);
    mode.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
    mode.dmPelsWidth = target[0];
    mode.dmPelsHeight = target[1];
    mode.dmDisplayFrequency = target[2];
    return ChangeDisplaySettingsExW(display.info.szDevice, &mode, nullptr, flags, nullptr)
           == DISP_CHANGE_SUCCESSFUL;
}

bool restore() {
    if (!lease.active) return true;
    DEVMODEW live{};
    // Keep the lease on transient query failure for an explicit retry. If
    // Windows reused this device name for a new panel, give up ownership.
    DISPLAY_DEVICEW panel{};
    if (!identify(lease.display.info.szDevice, panel)) return false;
    if (std::wcscmp(panel.DeviceID, lease.display.panel.DeviceID)) {
        lease.active = false;
        return false;
    }
    if (!read(lease.display.info.szDevice, ENUM_CURRENT_SETTINGS, live)) return false;
    // Never override a user or system change made during the preview.
    if (triple(live) != lease.applied || !eligible(live, lease.original.dmDisplayOrientation)) {
        lease.active = false;
        return true;
    }
    const auto target = triple(lease.original);
    if (triple(live) != target &&
        (!change(lease.display, target, CDS_TEST) ||
         !current(lease.display, live) || triple(live) != lease.applied ||
         !eligible(live, lease.original.dmDisplayOrientation) || !change(lease.display, target, 0) ||
         !current(lease.display, live) || triple(live) != target ||
         !eligible(live, lease.original.dmDisplayOrientation))) return false;
    lease.active = false;
    return true;
}

constexpr const char *unavailable = "DISPLAY_UNAVAILABLE";
constexpr const char *failed_restore = "DISPLAY_RESTORE";

std::string command(std::string_view input) {
    // ChangeDisplaySettingsEx may synchronously dispatch window messages.
    if (busy) return unavailable;
    busy = true;
    struct Guard { ~Guard() { busy = false; } } guard;
    if (input == "DISPLAY_RELEASE") return restore() ? "READY" : failed_restore;
    bool apply = input.substr(0, 12) == "DISPLAY_SET ";
    if (!apply && input.substr(0, 14) != "DISPLAY_MODES ") return unavailable;
    input.remove_prefix(apply ? 12 : 14);
    DWORD args[7]{};
    for (int i = 0; i < (apply ? 7 : 4); ++i) {
        if (i) {
            if (input.empty() || input.front() != ' ') return unavailable;
            input.remove_prefix(1);
        }
        auto result = std::from_chars(input.data(), input.data() + input.size(), args[i]);
        if (result.ec != std::errc{}) return unavailable;
        input.remove_prefix(result.ptr - input.data());
    }
    if (!input.empty()) return unavailable;
    Display display;
    DEVMODEW live{}, entry{};
    if (!locate(args, display) || !read(display.info.szDevice, ENUM_CURRENT_SETTINGS, live) ||
        !eligible(live, live.dmDisplayOrientation) || live.dmPelsWidth != args[2] ||
        live.dmPelsHeight != args[3]) return unavailable;
    std::set<Mode> modes;
    for (DWORD i = 0; ; ++i) {
        if (i == 16384) return unavailable;
        if (!read(display.info.szDevice, i, entry)) break;
        if (eligible(entry, live.dmDisplayOrientation)) modes.insert(triple(entry));
        if (modes.size() > 4096) return unavailable;
    }
    if (!modes.count(triple(live))) return unavailable;
    if (!apply) {
        std::string reply = "MODES " + std::to_string(live.dmDisplayFrequency);
        for (const auto &mode : modes)
            for (DWORD value : mode) reply += " " + std::to_string(value);
        return reply;
    }
    Mode target{args[4], args[5], args[6]};
    if (!modes.count(target) || (lease.active && (!same(lease.display, display) ||
        lease.applied != triple(live) || lease.original.dmDisplayOrientation != live.dmDisplayOrientation)))
        return unavailable;
    if (target == triple(live)) return "READY";
    if (!change(display, target, CDS_TEST | CDS_FULLSCREEN)) return unavailable;
    Display checked;
    if (!locate(args, checked) || !same(display, checked) || !current(display, entry) ||
        triple(entry) != triple(live) || !eligible(entry, live.dmDisplayOrientation)) return unavailable;
    // Keep the first desktop snapshot through successive previews. Verify
    // the driver's actual selection even after an unsuccessful switch.
    if (!lease.active) lease = {true, display, live, triple(live)};
    const bool ok = change(display, target, CDS_FULLSCREEN);
    if (!current(display, entry)) {
        lease.applied = target;
        return failed_restore;
    }
    lease.applied = triple(entry);
    if (ok && lease.applied == target && eligible(entry, live.dmDisplayOrientation)) return "READY";
    return restore() ? unavailable : failed_restore;
}
} // namespace screen_mode

std::string session_control(const std::string &request) {
    using namespace desktop;
    using namespace std::chrono_literals;
    if (std::this_thread::get_id() != owner) return "THREAD";
    if (request.rfind("DISPLAY_", 0) == 0) return screen_mode::command(request);
    static bool path_requested = false;
    static bool raster_requested = false;
    if (request == "PATH_STATUS") return attached_world() ? "READY" : "OFF";
    if (request == "FRAME_TIMING") {
        if (!game || !bus || game->data != bus || !game->frames) return "OFF";
        QRFrameTiming t{};
        if (!qr_cpu_take(&game->reader, bus, last, bus->epoch, &t)) return "UNAVAILABLE";
        std::ostringstream result;
        result << "CPU " << t.number << ' ' << t.epoch << ' ' << t.id << ' ' << t.start_us
               << ' ' << t.sample_us << ' ' << t.end_us << ' ' << t.input_id
               << ' ' << t.ingress_us << ' ' << t.consumed_us;
        return result.str();
    }
    if (request == "SERVER_INFO") return server_info(bus);
    if (request == "WINDOW") {
        std::wstring name = L"Local\\QuadRayWindow" + std::to_wstring(GetCurrentProcessId());
        auto event = OpenEventW(EVENT_MODIFY_STATE, FALSE, name.c_str());
        if (!event) return "WINDOW_SIGNAL";
        bool ok = SetEvent(event);
        CloseHandle(event);
        return ok ? "READY" : "WINDOW_SIGNAL";
    }
    if (request == "STOP") {
        path_requested = false;
        raster_requested = false;
        peer_link.close();
        peer_plan = {};
        sound.close();
        cancelled = true;
        candidate = {};
        looks = {};
        if (demo_listing.valid()) {
            if (demo_listing.wait_for(0s) != std::future_status::ready) return "STOPPING";
            try { demo_listing.get(); } catch (...) {}
        }
        if (looking.valid()) {
            if (looking.wait_for(0s) != std::future_status::ready) return "STOPPING";
            try { looking.get(); } catch (...) {}
        }
        if (checking_lan.valid()) {
            if (checking_lan.wait_for(0s) != std::future_status::ready) return "STOPPING";
            try { checking_lan.get(); } catch (...) {}
        }
        if (checking.valid()) {
            if (checking.wait_for(0s) != std::future_status::ready) return "STOPPING";
            try { checking.get(); } catch (...) {}
        }
        if (scanning.valid()) {
            if (scanning.wait_for(0s) != std::future_status::ready) return "STOPPING";
            try { scanning.get(); } catch (...) {}
        }
        if (preparing.valid()) {
            if (preparing.wait_for(0s) != std::future_status::ready) return "STOPPING";
            try { game = preparing.get(); } catch (...) {}
        }
        bus = nullptr;
        last = 0;
        if (game) {
            stopping = std::async(std::launch::async, [](Game ended) { return ended->close(); }, std::move(game));
        }
        if (stopping.valid()) {
            if (stopping.wait_for(0s) != std::future_status::ready) return "STOPPING";
            if (!stopping.get() && !exit_uncertain) return "DEMO_WRITE";
        }
        return exit_uncertain ? "STOP_FAILED" : "IDLE";
    }
    if (stopping.valid()) return "STOPPING";
    if (exit_uncertain) return "STOP_FAILED";
    const bool timed = request == "LAN_STATUS_TIMED";
    const auto peer_clock = [] {
        using namespace std::chrono;
        return static_cast<std::uint64_t>(duration_cast<milliseconds>(
            steady_clock::now().time_since_epoch()).count());
    };
    if (peer_link.active()) {
        if (!timed && request != "LAN_STATUS") return "BUSY";
        unsigned elapsed = qr::lan::Exchange::no_ping;
        std::string result = peer_link.poll(peer_clock(), timed ? &elapsed : nullptr);
        if (elapsed != qr::lan::Exchange::no_ping) result += " " + std::to_string(elapsed);
        return result;
    }
    if (checking_lan.valid()) {
        if (!timed && request != "LAN_STATUS") return "BUSY";
        if (checking_lan.wait_for(0s) != std::future_status::ready) return "CHECKING";
        const auto plan = std::move(peer_plan);
        peer_plan = {};
        const auto identity = checking_lan.get();
        if (cancelled) return "CANCELLED";
        if (!plan.port) return "LAN_VERIFIED";
        return peer_link.start(plan.role, identity, plan.here, plan.remote, plan.port, peer_clock());
    }
    if (demo_listing.valid()) {
        if (request != "DEMO_LIST_STATUS") return "BUSY";
        if (demo_listing.wait_for(0s) != std::future_status::ready) return "CHECKING";
        auto ids = demo_listing.get();
        if (cancelled) return "CANCELLED";
        std::string result = "DEMOS";
        for (const auto &id : ids) result += " " + id;
        return result;
    }
    const auto demo_rate = [](LONG n) { return n == 0 || n == 1 || n == 2 || n == 4 || n == 8 || n == 16; };
    if (request == "DEMO_TIME" || request.compare(0, 10, "DEMO_RATE ") == 0) {
        if (!game || !game->replay || !bus || game->data != bus || !game->live()) return "BUSY";
        auto &controls = *reinterpret_cast<QRDesktopBus *>(bus);
        if (InterlockedCompareExchange(&controls.playback, 0, 0) != 2) return "BUSY";
        const LONG position = InterlockedCompareExchange(&controls.demo_ms, 0, 0);
        if (request == "DEMO_TIME") return "TIME " + std::to_string(position);
        LONG rate = 0;
        if (!(std::istringstream(request.substr(10)) >> rate) || request != "DEMO_RATE " + std::to_string(rate)
                || !demo_rate(rate) || position < controls.demo_target) return "BUSY";
        InterlockedExchange(&controls.demo_rate, rate);
        return "READY";
    }
    if (request.compare(0, 7, "RECORD_") == 0) {
        if (!game || !bus || game->data != bus || game->replay || !game->live()) return "BUSY";
        auto &controls = *reinterpret_cast<QRDesktopBus *>(bus);
        const LONG epoch = bus->epoch;
        if (!match_hold(controls, epoch)) return "BUSY";
        const auto id = std::to_string(epoch);
        const auto status = game->record_status();
        if (request == "RECORD_STATUS " + id) return status;
        const bool start = request == "RECORD_START " + id;
        if (!start && request != "RECORD_STOP " + id) return "BUSY";
        if (status != (start ? "READY" : "RECORDING") || !match_hold(controls, epoch)) return "BUSY";
        return InterlockedCompareExchange64(&controls.record_request, qr_record_code(epoch, start), 0)
                   ? "BUSY" : "QUEUED";
    }
    if (looking.valid()) {
        if (request != "APPEARANCE_STATUS") return "BUSY";
        if (looking.wait_for(0s) != std::future_status::ready) return "CHECKING";
        auto ready = looking.get();
        if (cancelled) return "CANCELLED";
        std::string reply = "APPEARANCES";
        for (const auto &choice : ready.choices) reply += " " + choice;
        looks = std::move(ready);
        return reply;
    }
    if (checking.valid()) {
        if (request != "CONTENT_STATUS") return "BUSY";
        if (checking.wait_for(0s) != std::future_status::ready) return "CHECKING";
        auto checked = checking.get();
        if (cancelled) return "CANCELLED";
        candidate = std::move(checked);
        return "VERIFIED " + std::to_string(candidate.mode);
    }
    // Read-only validation for the current offline session. Never change
    // storage roots, content selections or game state while editing keys.
    if (request.compare(0, 14, "MATCH_STORAGE ") == 0) {
        if (!game || !bus || game->data != bus || !game->live() || !bus->connected) return "ENGINE_EXIT";
        auto *controls = reinterpret_cast<QRDesktopBus *>(bus);
        const LONG expected = bus->epoch;
        const auto prefix = "MATCH_STORAGE " + std::to_string(expected) + " ";
        if (request.compare(0, prefix.size(), prefix) != 0 || !match_hold(*controls, expected))
            return "BUSY";
        auto path = fs::u8path(request.substr(prefix.size()));
        path.make_preferred();
        if (path != state) return "ROOT_UNSAFE";
        qr::safe_root(state);
        return match_hold(*controls, expected) ? "READY" : "BUSY";
    }
    const bool lineup = request.compare(0, 14, "LINEUP_STATUS ") == 0 ||
                        request.compare(0, 8, "BOT_ADD ") == 0 || request.compare(0, 9, "BOT_DROP ") == 0;
    if (lineup || request.compare(0, 5, "SIDE ") == 0 || request.compare(0, 12, "SIDE_STATUS ") == 0 ||
        request.compare(0, 6, "ORDER ") == 0 || request.compare(0, 13, "ORDER_STATUS ") == 0) {
        if (!game || !bus || game->data != bus || !game->live() || game->mode != 1 ||
            game->stage >= 0 || game->rules.bots.empty() || !game->skirmish_epoch ||
            !skirmish_rules()) return "BUSY";
        auto &controls = *reinterpret_cast<QRDesktopBus *>(bus);
        if (lineup) return lineup_control(controls, game->rules.rule, request);
        return side_control(controls, game->rules.rule, request);
    }
    if (request == "PAUSE 1" || request == "PAUSE 0" || request == "PAUSE_STATUS") {
        if (!game || !bus || !game->live()) return "ENGINE_EXIT";
        auto *controls = reinterpret_cast<QRDesktopBus *>(bus);
        if (controls->version != QR_DESKTOP_CONTROLS) return "BUILD_VERSION";
        if (request != "PAUSE_STATUS") {
            if (request.back() == '1' && !bus->connected) return "CONNECTING";
            InterlockedExchange(&controls->pause_request, request.back() == '1' ? 1 : 0);
            return "READY";
        }
        const LONG applied = InterlockedCompareExchange(&controls->pause_applied, 0, 0);
        return std::string(applied ? "PAUSED " : "RUNNING ") + std::to_string(bus->clock_ms);
    }
    if (request == "SOUND_STATUS" && game && game->live() && bus) {
        auto *controls = reinterpret_cast<QRDesktopBus *>(bus);
        if (InterlockedCompareExchange(&controls->sound_ready, 0, 0) != 1) return "NO_OUTPUT";
        return controls->output[0] ? "SELECTED" : "DEFAULT";
    }
    if (request == "ROUND_STATUS") {
        // The VM can already have entered the next epoch. Keep the first
        // completed one until this particular match owner is retired.
        if (!game || !bus || game->replay || game->stage >= 0 || !game->live() ||
            game->rules.bots.empty() || game->skirmish_epoch <= 0) return "SKIRMISH_INVALID";
        auto &controls = *reinterpret_cast<QRDesktopBus *>(bus);
        if (controls.version != QR_DESKTOP_CONTROLS || controls.campaign.rejected)
            return "SKIRMISH_INVALID";
        const LONG finished = InterlockedCompareExchange(&controls.round_exit_epoch, 0, 0);
        if (!finished) return "PLAYING";
        if (finished < game->skirmish_epoch || finished > bus->epoch) return "SKIRMISH_INVALID";
        return "FINISHED " + std::to_string(finished);
    }
    if (request == "STAGE_ROSTER") {
        if (!game || game->stage < 0 || !campaign_rules(false)) return "STAGE_RULES";
        return campaign_rules() ? "READY" : "PENDING";
    }
    if (request == "TRAINING_LIFE" && game && game->stage == 0 && bus && bus->connected)
        return bus->human_health > 0 ? "ALIVE" : "DEAD";
    if (request == "RESULT" || request == "FINALIZE") return standings(request == "FINALIZE");
    if (scanning.valid()) {
        if (request != (scanning_roster ? "ROSTER_STATUS" : "CATALOG_STATUS")) return "BUSY";
        if (scanning.wait_for(0s) != std::future_status::ready) return "CHECKING";
        campaign = scanning.get();
        return scanning_roster ? roster_reply() : catalog_reply();
    }
    if (request == "ACCEPT") {
        if (!game || !game->live() || !bus || !bus->connected || !bus->displayed)
            return "ENGINE_EXIT";
        auto *controls = reinterpret_cast<QRDesktopBus *>(bus);
        if (controls->output[0] && InterlockedCompareExchange(&controls->sound_ready, 0, 0) != 1)
            return "SOUND_DEVICE";
        // A replay cannot commit a pending installation choice or credit a stage.
        if (game->replay) {
            if (InterlockedCompareExchange(&controls->playback, 0, 0) != 2) return "DEMO_INVALID";
            return InterlockedCompareExchange(&controls->demo_ms, 0, 0) >= controls->demo_target
                       ? "READY" : "CONNECTING";
        }
        if (!accept_campaign_frame()) return "STAGE_RULES";
        const LONG initial = bus->epoch;
        if (!skirmish_rules()) return "SKIRMISH_RULES";
        if (!game->rules.bots.empty() && !game->skirmish_epoch) {
            if (initial != bus->epoch || !bus->connected) return "SKIRMISH_RULES";
            game->skirmish_epoch = initial;
        }
        if (!game->pending_selection) publish_selection();
        return "READY";
    }
    // QR_Match accumulates local server weapon IDs. Scope a before/after
    // sample to the same live Classic session without changing STATUS.
    if (request.rfind("WEAPON_BITS ", 0) == 0) {
        if (!game || !bus || game->data != bus || game->mode != 1 || game->replay ||
            !game->live() || !bus->connected || bus->shutdown) return "BUSY";
        const LONG expected = bus->epoch;
        if (expected <= 0 || request != "WEAPON_BITS " + std::to_string(expected)) return "BUSY";
        const LONG bits = InterlockedCompareExchange(&bus->weapon_bits, 0, 0);
        if (expected != bus->epoch || !bus->connected) return "BUSY";
        return std::to_string(bits);
    }
    if (request == "STATUS") {
        if (preparing.valid()) {
            if (preparing.wait_for(0s) != std::future_status::ready) return "CHECKING";
            game = preparing.get();
            bus = game->data;
            last = 0;
        }
        if (!game) return "IDLE";
        if (!game->live()) return "ENGINE_EXIT";
        if (game->replay) {
            auto &controls = *reinterpret_cast<QRDesktopBus *>(bus);
            const auto phase = InterlockedCompareExchange(&controls.playback, 0, 0);
            if (phase == 3) return "DEMO_END";
            if (phase == 2 && InterlockedCompareExchange(&controls.demo_ms, 0, 0) < controls.demo_target)
                return "CONNECTING";
            if (phase < 1 || phase > 3) return "DEMO_INVALID";
        }
        if (!game->rules.bots.empty() && reinterpret_cast<QRCampaignBus *>(bus)->rejected)
            return "SKIRMISH_INVALID";
        if (game->stage >= 0 && reinterpret_cast<QRCampaignBus *>(bus)->rejected)
            return "STAGE_RULES";
        if (!bus->connected) return "CONNECTING";
        if (game->accepted_epoch && game->accepted_epoch != bus->epoch) return "STAGE_RULES";
        if (game->pending_selection && campaign_rules()) publish_selection();
        std::ostringstream s;
        s << "ACTIVE " << bus->epoch << ' ' << bus->end_count << ' ' << bus->shots << ' '
          << bus->human_moved << ' ' << bus->bot_moved << ' ' << bus->respawn_player << ' '
          << bus->human_score << ' ' << bus->bot_score << ' ' << bus->wrong << ' ' << bus->overflow;
        return s.str();
    }
    if (game || preparing.valid()) return "BUSY";
    // PATH v1 is a one-shot selection immediately before an idle launch.
    // A failed request must not opt the next match into path tracing.
    const bool path_view = std::exchange(path_requested, false);
    const bool raster_sr = std::exchange(raster_requested, false);
    if (request.compare(0, 5, "ROOT ") == 0) {
        auto path = fs::u8path(request.substr(5));
        path.make_preferred();
        qr::safe_root(path);
        if (state != path) {
            campaign = {};
            candidate = {};
            selected_content = {};
            looks = {};
            selected_look.clear();
            player_name = "Player";
            setup_request.clear();
            sound.close();
            sound.selected.clear();
        }
        state = path;
        return "READY";
    }
    if (state.empty()) return "ROOT_UNSAFE";
    if (request == "PATH 1" || request == "PATH 0") {
        path_requested = request == "PATH 1";
        return "READY";
    }
    if (request == "RASTER_SR 1") {
        raster_requested = true;
        return "READY";
    }
    const auto stage_request = [path_view, raster_sr] {
        StageRequest stage;
        stage.player = player_name;
        stage.setup = setup_request;
        stage.output = sound.selected;
        stage.path_view = path_view;
        stage.raster_sr = raster_sr;
        return stage;
    };
    if (timed || request == "LAN_STATUS") return "LAN_IDLE";
    const bool direct = request.compare(0, 9, "LAN_PEER ") == 0;
    if (direct || request.compare(0, 10, "LAN_FILES ") == 0) {
        int mode, rule;
        unsigned index;
        constexpr unsigned masks[] = {1, 2, 0, 4, 8};
        std::istringstream fields(request.substr(direct ? 9 : 10));
        if (!(fields >> mode >> rule >> index) ||
            mode < 1 || mode > 3 || rule < 0 || rule > 4 || !masks[rule]) return "LAN_INVALID";
        PeerPlan plan;
        auto canonical = std::string(direct ? "LAN_PEER " : "LAN_FILES ") + std::to_string(mode) + " " +
                         std::to_string(rule) + " " + std::to_string(index);
        if (direct) {
            std::string role;
            if (!(fields >> role >> plan.here >> plan.remote >> plan.port) ||
                plan.port < 1024 || plan.port > 65535 || plan.here == plan.remote ||
                !qr::lan::allowed(plan.here) || !qr::lan::allowed(plan.remote) ||
                (plan.here.find("127.") == 0) != (plan.remote.find("127.") == 0)) return "LAN_INVALID";
            if (role == "host") plan.role = qr::peer::Kind::offer;
            else if (role == "join") plan.role = qr::peer::Kind::join;
            else if (role == "spectate") plan.role = qr::peer::Kind::spectate;
            else return "LAN_INVALID";
            canonical += " " + role + " " + plan.here + " " + plan.remote + " " + std::to_string(plan.port);
        }
        if (request != canonical) return "LAN_INVALID";
        ContentChoice source;
        std::string map;
        if (mode == 1) {
            if (!scanning_roster || campaign.verified.empty() || index >= campaign.roster.arenas.size() ||
                !(campaign.roster.arenas[index].modes & masks[rule])) return "LAN_INVALID";
            source = {mode, campaign.selection, campaign.verified};
            map = campaign.roster.arenas[index].map;
        } else {
            if (rule || index) return "LAN_INVALID";
            source = source_for(mode, {});
            map = mode == 2 ? "relay" : "campgrounds";
        }
        cancelled = false;
        checking_lan = std::async(std::launch::async, check_lan, state, std::move(source), rule, std::move(map));
        peer_plan = std::move(plan);
        return "CHECKING";
    }
    if (request.size() == 11 && request.compare(0, 10, "DEMO_LIST ") == 0) {
        const int mode = request[10] - '0';
        if (mode < 1 || mode > 3) return "DEMO_INVALID";
        cancelled = false;
        demo_listing = std::async(std::launch::async, [root = state, mode] {
            CancellationScope cancel;
            return demos::list(root, mode);
        });
        return "CHECKING";
    }
    if (request.compare(0, 10, "PLAY_DEMO ") == 0 || request.compare(0, 10, "SEEK_DEMO ") == 0) {
        const bool rebuilding = request.front() == 'S';
        if (request.size() < 43 || request[11] != ' ' || request[10] < '1' || request[10] > '3' ||
            !demos::valid_id(request.substr(12, 31))) return "DEMO_INVALID";
        auto stage = stage_request();
        if (rebuilding) {
            const auto suffix = request.substr(43);
            if (!(std::istringstream(suffix) >> stage.demo_target >> stage.demo_rate) ||
                stage.demo_target < 0 || !demo_rate(stage.demo_rate) ||
                suffix != " " + std::to_string(stage.demo_target) + " " + std::to_string(stage.demo_rate))
                return "DEMO_INVALID";
        } else if (request.size() != 43) return "DEMO_INVALID";
        const auto choice = source_for(request[10] - '0', {});
        campaign = {};
        cancelled = false;
        stage.verified = choice.verified;
        stage.demo_id = request.substr(12, 31);
        preparing = std::async(std::launch::async, desktop::prepare, choice.mode, state, choice.folder, stage);
        return "CHECKING";
    }
    if (request == "CONTENT_DISCARD") {
        candidate = {};
        return "READY";
    }
    if (request.size() >= 10 && request.compare(0, 8, "CONTENT ") == 0 && request[9] == ' ') {
        candidate = {};
        const auto choice = source_for(request[8] - '0', fs::u8path(request.substr(10)));
        cancelled = false;
        checking = std::async(std::launch::async, check_content, state, choice);
        return "CHECKING";
    }
    if (request.compare(0, 12, "CONTENT_USE ") == 0) {
        if (!candidate.mode || request.substr(12) != std::to_string(candidate.mode))
            return "INPUT_MODE";
        const int mode = candidate.mode;
        looks = {};
        selected_content.at(mode) = std::move(candidate);
        candidate = {};
        campaign = {};
        return "READY";
    }
    if (request.compare(0, 6, "SOUND_") == 0) return sound.command(install(), request);
    if (request == "CLEAR_CATALOG") {
        campaign = {};
        return "READY";
    }
    if (request == "APPEARANCES") {
        looks = {};
        cancelled = false;
        looking = std::async(std::launch::async, load_looks, state, source_for(1, {}));
        return "CHECKING";
    }
    if (request == "CLEAR_APPEARANCES") {
        looks = {};
        return "READY";
    }
    if (request.compare(0, 5, "LOOK ") == 0) {
        selected_look.clear();
        const auto choice = request.substr(5);
        if (!qr::AppearanceCatalog::valid(choice)) return "APPEARANCE_INVALID";
        selected_look = choice;
        return "READY";
    }
    if (request.compare(0, 7, "PLAYER ") == 0) {
        selected_look.clear();
        auto label = request.substr(7);
        if (!valid_player(label)) return "PLAYER_INVALID";
        player_name = label;
        sound.selected.clear();
        setup_request.clear();
        return "READY";
    }
    if (request.compare(0, 5, "SETUP") == 0) {
        setup_request.clear();
        if (request.size() < 7 || request[5] != ' ') return "SETUP_INVALID";
        auto options = request.substr(6);
        try { qr::preference_config(options); }
        catch (const std::invalid_argument &) { return "SETUP_INVALID"; }
        setup_request = options;
        return "READY";
    }
    if (request.compare(0, 8, "CATALOG ") == 0 || request.compare(0, 7, "ROSTER ") == 0) {
        campaign = {};
        cancelled = false;
        scanning_roster = request.front() == 'R';
        const auto choice = source_for(1, fs::u8path(request.substr(scanning_roster ? 7 : 8)));
        scanning = std::async(std::launch::async, load_catalog, state, choice, scanning_roster);
        return "CHECKING";
    }
    if (request == "CATALOG_KEY" && !campaign.stages.empty())
        return qr::input_detail::campaign_key(campaign.verified);
    if (request.compare(0, 6, "MATCH ") == 0) {
        auto stage = stage_request();
        stage.look = selected_look;
        const auto &list = campaign.roster;
        try { stage.rules = qr::skirmish(list, request.substr(6)); }
        catch (const std::invalid_argument &) { return "SKIRMISH_INVALID"; }
        stage.map = list.arenas.at(stage.rules.arena).map;
        stage.verified = campaign.verified;
        for (const auto &bot : stage.rules.bots) {
            stage.names.push_back(list.bots.at(bot.index));
            stage.characters.push_back(campaign.characters.at(bot.index));
        }
        cancelled = false;
        preparing = std::async(std::launch::async, desktop::prepare, 1, state, campaign.selection, stage);
        return "CHECKING";
    }
    if (request.compare(0, 6, "STAGE ") == 0) {
        std::istringstream input(request.substr(6));
        auto stage = stage_request();
        stage.look = selected_look;
        std::string more;
        if (!(input >> stage.index >> stage.skill) || input >> more || stage.skill < 1 || stage.skill > 5 ||
            stage.index < 0 || static_cast<size_t>(stage.index) >= campaign.stages.size()) return "STAGE_INVALID";
        stage.map = campaign.stages[stage.index].map;
        stage.names = campaign.stages[stage.index].opponents;
        for (const auto &name : stage.names) {
            auto found = campaign.opponents.find(qr::catalog_detail::lower(name));
            if (found == campaign.opponents.end()) return "STAGE_INVALID";
            stage.characters.push_back(found->second);
        }
        stage.verified = campaign.verified;
        cancelled = false;
        preparing = std::async(std::launch::async, desktop::prepare, 1, state, campaign.selection, stage);
        return "CHECKING";
    }
    if (request.size() >= 8 && request.compare(0, 6, "START ") == 0 && request[7] == ' ') {
        campaign = {};
        cancelled = false;
        auto stage = stage_request();
        const auto choice = source_for(request[6] - '0', fs::u8path(request.substr(8)));
        if (choice.mode == 1) stage.look = selected_look;
        stage.verified = choice.verified;
        preparing = std::async(std::launch::async, desktop::prepare, choice.mode, state, choice.folder, stage);
        return "CHECKING";
    }
    return "UNKNOWN";
}

void control(void *,GDExtensionClassInstancePtr,const GDExtensionConstVariantPtr *args,
             GDExtensionInt n,GDExtensionVariantPtr result,GDExtensionCallError *error) {
    error->error = GDEXTENSION_CALL_OK;
    constexpr auto kind = GDEXTENSION_VARIANT_TYPE_STRING;
    auto type = api<GDExtensionInterfaceVariantGetType>("variant_get_type");
    std::string reply = "ARGUMENT";
    if (n == 1 && type(args[0]) == kind) {
        auto raw = api<GDExtensionInterfaceGetVariantGetInternalPtrFunc>("variant_get_ptr_internal_getter")(kind);
        auto string = raw(const_cast<void *>(args[0]));
        auto utf = api<GDExtensionInterfaceStringToUtf8Chars>("string_to_utf8_chars");
        int64_t count = utf(string,nullptr,0);
        if (count > 0 && count <= 4096) {
            std::string request(count, '\0');
            utf(string,request.data(),count);
            try { reply = session_control(request); }
            catch (const qr::Fault &issue) { reply = issue.what(); }
            catch (...) { reply = "STATE_WRITE"; }
        }
    }
    void *s = nullptr;
    api<GDExtensionInterfaceStringNewWithUtf8Chars>("string_new_with_utf8_chars")(&s,reply.c_str());
    api<GDExtensionInterfaceGetVariantFromTypeConstructor>("get_variant_from_type_constructor")(kind)(result,&s);
    api<GDExtensionInterfaceVariantGetPtrDestructor>("variant_get_ptr_destructor")(kind)(&s);
}
#endif
void init(void *,GDExtensionInitializationLevel level) {
    if(level!=GDEXTENSION_INITIALIZATION_SCENE) return;
    owner=std::this_thread::get_id();
#ifndef QR_DESKTOP
    bus=qr_connect();
    if(!bus) return;
    world=qr_world_map(&world_handle);
#endif
    Name cls("ArenaTransport"), parent("Object"), method("receive"), empty("");
    GDExtensionClassCreationInfo6 info{};
    info.is_abstract=info.is_exposed=true;
    info.free_instance_func=[](void *,GDExtensionClassInstancePtr){};
    api<GDExtensionInterfaceClassdbRegisterExtensionClass6>("classdb_register_extension_class6")(
        library,&cls.p,&parent.p,&info);
    void *hint=nullptr;
    api<GDExtensionInterfaceStringNewWithLatin1Chars>("string_new_with_latin1_chars")(&hint,"");
    GDExtensionPropertyInfo property{};
    property.type=GDEXTENSION_VARIANT_TYPE_NIL;
    property.name=property.class_name=&empty.p;
    property.hint_string=&hint;
    property.usage=131072; // Variant
    GDExtensionClassMethodInfo call{};
    call.name=&method.p;
    call.method_flags=GDEXTENSION_METHOD_FLAG_STATIC|GDEXTENSION_METHOD_FLAG_VARARG;
    call.has_return_value=true;
    call.return_value_info=&property;
    call.call_func=receive;
    api<GDExtensionInterfaceClassdbRegisterExtensionClassMethod>("classdb_register_extension_class_method")(
        library,&cls.p,&call);
#ifdef QR_DESKTOP
    Name image("preview");
    call.name=&image.p;
    call.call_func=preview;
    api<GDExtensionInterfaceClassdbRegisterExtensionClassMethod>("classdb_register_extension_class_method")(
        library,&cls.p,&call);
    Name session("control");
    call.name=&session.p;
    call.call_func=control;
    api<GDExtensionInterfaceClassdbRegisterExtensionClassMethod>("classdb_register_extension_class_method")(
        library,&cls.p,&call);
#endif
    Name send("send_event");
    call.name=&send.p;
    call.has_return_value=false;
    call.return_value_info=nullptr;
    call.call_func=send_event;
    api<GDExtensionInterfaceClassdbRegisterExtensionClassMethod>("classdb_register_extension_class_method")(
        library,&cls.p,&call);
    api<GDExtensionInterfaceVariantGetPtrDestructor>("variant_get_ptr_destructor")(
        GDEXTENSION_VARIANT_TYPE_STRING)(&hint);
}
void fini(void *,GDExtensionInitializationLevel level) {
    if(level!=GDEXTENSION_INITIALIZATION_SCENE) return;
#ifdef QR_DESKTOP
    screen_mode::command("DISPLAY_RELEASE");
    // Normal exits have drained through the frame loop. On emergency unload
    // no worker can survive the extension code it is running.
    while (session_control("STOP") == "STOPPING") Sleep(5);
    desktop::sound.finish();
#else
    if(!bus) return;
#endif
    Name cls("ArenaTransport");
    api<GDExtensionInterfaceClassdbUnregisterExtensionClass>("classdb_unregister_extension_class")(
        library,&cls.p);
#ifndef QR_DESKTOP
    InterlockedExchange(&bus->shutdown,1);
    if(world){UnmapViewOfFile(world); CloseHandle(world_handle); world=nullptr; world_handle=nullptr;}
    UnmapViewOfFile(bus); bus=nullptr;
#endif
}
}
extern "C" __declspec(dllexport) GDExtensionBool arena_entry(
    GDExtensionInterfaceGetProcAddress get,GDExtensionClassLibraryPtr lib,GDExtensionInitialization *i) {
    if(!get || !lib || !i) return false;
    lookup=get; library=lib;
    i->minimum_initialization_level=GDEXTENSION_INITIALIZATION_SCENE;
    i->userdata=nullptr; i->initialize=init; i->deinitialize=fini;
    return true;
}
