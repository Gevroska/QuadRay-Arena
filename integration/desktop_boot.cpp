// SPDX-License-Identifier: GPL-2.0-or-later
// Private Windows launcher. Validate the paired player before loading any project code.
#include "desktop_inputs.hpp"
#include <shlobj.h>
#include <shellapi.h>
#include <map>
#include <string>
#include <player_hashes.h>
#ifdef QR_EMBEDDED_CAREER
#include <bcrypt.h>
#endif

namespace {
namespace fs = std::filesystem;
using qr::Fault;
using qr::input_detail::Handle;

fs::path location() {
    wchar_t file[MAX_PATH];
    DWORD n = GetModuleFileNameW(nullptr, file, MAX_PATH);
    if (!n || n >= MAX_PATH) throw Fault("APP_PATH");
    auto folder = fs::path(file).parent_path();
    qr::safe_root(folder);
    return folder;
}

fs::path storage(const fs::path &app) {
    wchar_t path[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(L"QUADRAY_STATE", path, MAX_PATH);
    if (n >= MAX_PATH) throw Fault("STATE_PATH");
    fs::path root;
    if (n) {
        root = qr::input_detail::local_path(path);
    } else {
        BROWSEINFOW choice{};
        choice.lpszTitle = L"Choose a private, local, unsynced folder for QuadRay Arena saves and caches.";
        choice.ulFlags = BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE;
        auto id = SHBrowseForFolderW(&choice);
        if (!id) throw Fault("CANCELLED");
        bool valid = SHGetPathFromIDListW(id, path);
        CoTaskMemFree(id);
        if (!valid) throw Fault("STATE_PATH");
        qr::safe_root(path);
        root = fs::path(path) / L"QuadRay State";
    }
    qr::input_detail::separate(app, root);
    if (!n) fs::create_directory(root);
    qr::safe_root(root);
    return root;
}

void diagnostic(HANDLE file, const std::string &message) {
    std::string line = message + "\r\n";
    DWORD count = 0;
    if (!WriteFile(file, line.data(), static_cast<DWORD>(line.size()), &count, nullptr) ||
        count != line.size()) throw Fault("STATE_WRITE");
}

std::wstring checks() {
    int count = 0;
    auto args = CommandLineToArgvW(GetCommandLineW(), &count);
    if (!args) throw Fault("ARGUMENT");
    std::wstring option = count > 1 ? args[1] : L"";
    std::wstring modes = count > 2 ? args[2] : L"";
    LocalFree(args);
    if (count == 1) return L"";
    if (count == 2 && (option == L"--safe-video" || option == L"--menu-test" || option == L"--campaign-quick" ||
                       option == L"--campaign-tier-quick" || option == L"--campaign-test" || option == L"--path-quick" ||
                       option == L"--path-campaign" || option == L"--skirmish-test")) return option;
    if (count != 3 || (option != L"--verify" && option != L"--match-test") ||
        modes.empty() || modes.size() > 256 || modes.find_first_not_of(L"abcdefghijklmnopqrstuvwxyz,") != std::wstring::npos)
        throw Fault("ARGUMENT");
    return option + L" " + modes;
}

// Only the live handles exclude another writer. Reuse an existing lock file.
struct SaveWriter : Handle {
    explicit SaveWriter(const fs::path &lockfile)
        : Handle(CreateFileW(lockfile.c_str(), GENERIC_READ | GENERIC_WRITE, 0,
                             nullptr, OPEN_ALWAYS, FILE_FLAG_OPEN_REPARSE_POINT, nullptr)) {
        if (value == INVALID_HANDLE_VALUE)
            throw Fault(GetLastError() == ERROR_SHARING_VIOLATION ? "STATE_BUSY" : "STATE_WRITE");
        qr::input_detail::check_handle(value, lockfile, false);
    }
};

// The launcher alone owns this unnamed job. If it exits during handoff,
// Windows retires the suspended child and releases its copy of the writer.
struct WindowStartup {
    Handle job{CreateJobObjectW(nullptr, nullptr)};

    bool attach(HANDLE process, const SaveWriter &writer) const {
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION policy{};
        policy.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        HANDLE child_writer = nullptr;
        return job.value && SetInformationJobObject(job.value, JobObjectExtendedLimitInformation,
                                                    &policy, sizeof(policy)) &&
               AssignProcessToJobObject(job.value, process) &&
               DuplicateHandle(GetCurrentProcess(), writer.value, process, &child_writer,
                               0, FALSE, DUPLICATE_SAME_ACCESS);
    }

    bool resume(HANDLE thread) const {
        // Once running, the window must survive launcher exit and keep its
        // exclusive handle until it finishes saving and exits itself.
        if (ResumeThread(thread) != 1) return false;
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION policy{};
        return SetInformationJobObject(job.value, JobObjectExtendedLimitInformation, &policy, sizeof(policy));
    }
};

int launch(const fs::path &app, const fs::path &root, const std::wstring &test, HANDLE log) {
    diagnostic(log, "PREFLIGHT");
    SaveWriter writer(root / L"player.lock");
#ifdef QR_EMBEDDED_CAREER
    // Keep the writer across clean match handoffs. The simulation owns
    // process-lifetime state. Never restart on a crash or an ordinary exit.
    constexpr DWORD career_exit = 0x51520000;
    // The high bank carries the debug view for this launch chain only.
    constexpr DWORD presets = 26 * 5 * 8 * 2 * 4;
    constexpr DWORD combinations = presets * 2;
    constexpr DWORD keep_path = 0x8000;
    static_assert(combinations < keep_path);
    DWORD next = combinations;
    if (!test.empty() && test != L"--safe-video") throw Fault("ARGUMENT");
    // The local launcher supplies a pinned Classic installation. Bind the
    // whole sequence to its content, without exporting a filesystem path.
    std::string record;
    qr::input_detail::recorded_root(qr::input_detail::record(root, 1), 1, record);
    const auto career_key = qr::input_detail::campaign_key(record);
    for (;;) {
    qr::verify_file(app / "simulation.dll", player_sim);
    qr::verify_file(app / "renderer_opengl1.dll", player_renderer);
    qr::verify_file(app / "SDL2.dll", player_sdl);
#endif
    qr::verify_file(app / "window.exe", player_exe);
    qr::verify_file(app / "window.pck", player_pck);
    qr::verify_file(app / "native.dll", player_dll);
    wchar_t win[MAX_PATH];
    DWORD n = GetWindowsDirectoryW(win, MAX_PATH);
    if (!n || n >= MAX_PATH) throw Fault("SYSTEM_PATH");
    // All writes, including graphics caches and engine diagnostics, stay in
    // this operator-selected private folder. No inherited development paths.
    std::map<std::wstring, std::wstring> values = {
        {L"APPDATA", root}, {L"LOCALAPPDATA", root}, {L"PATH", fs::path(win) / L"System32"},
        {L"QUADRAY_STATE", root}, {L"SYSTEMROOT", win}, {L"TEMP", root}, {L"TMP", root},
        {L"USERPROFILE", root}, {L"WINDIR", win}, {L"__GL_SHADER_DISK_CACHE_PATH", root}};
#ifdef QR_EMBEDDED_CAREER
    unsigned char id[16];
    if (BCryptGenRandom(nullptr, id, sizeof(id), BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0)
        throw Fault("SESSION_ID");
    std::wstring session = L"Local\\QRArena";
    for (auto v : id) {
        constexpr wchar_t hex[] = L"0123456789abcdef";
        session += hex[v >> 4];
        session += hex[v & 15];
    }
    values[L"QR_SESSION"] = session;
    values[L"QR_DESKTOP"] = L"1";
    values[L"QR_CAMPAIGN"] = L"2";
    values[L"QR_FRAME_TIMING"] = L"1";
    values[L"QR_REFLEX_DESKTOP"] = L"1";
    values[L"QR_CAREER_KEY"] = std::wstring(career_key.begin(), career_key.end());
    if (next != combinations) {
        values[L"QR_CAREER_NEXT"] = std::to_wstring(next);
        if (((next & ~keep_path) % presets) / (presets / 4) == 3) {
            values[L"QR_PATH_VIEW"] = L"1";
            values[L"QR_DESKTOP_WORLD"] = L"1";
        }
    }
    // Embedded simulation inherits the camera protocol at process start.
    // Extra camera metadata alone never selects a reconstruction route.
    if (!values.count(L"QR_PATH_VIEW")) values[L"QR_RASTER_SR"] = L"1";
#endif
    std::wstring env;
    for (const auto &item : values) {
        env += item.first + L"=" + item.second;
        env.push_back(0);
    }
    for (int attempt = 0; attempt < 2; ++attempt) {
        qr::prepare_local_cache(root);
        diagnostic(log, attempt ? "WINDOW_RETRY" : "WINDOW_START");
        STARTUPINFOW si{};
        si.cb = sizeof(si);
        PROCESS_INFORMATION pi{};
        auto trace = root / (L"window-" + std::to_wstring(GetCurrentProcessId()) + L"-" +
                             std::to_wstring(GetTickCount64()) + L".log");
        if (qr::input_detail::exists_at(trace)) throw Fault("STATE_WRITE");
        std::wstring command = L"window.exe ";
        // The pack defaults to a window so recovery works before scripts run.
        if (test == L"--safe-video") command += L"--windowed --resolution 960x540 ";
        else command += L"--fullscreen ";
#ifdef QR_EMBEDDED_CAREER
        command += L"--render-thread safe --rendering-driver vulkan ";
#endif
        command += L"--disable-crash-handler --audio-driver Dummy --log-file \"" +
                               trace.wstring() + L"\" -- " + test;
        if (!CreateProcessW((app / L"window.exe").c_str(), command.data(), nullptr, nullptr, FALSE,
                            CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED, env.data(), app.c_str(), &si, &pi))
            throw Fault("WINDOW_START");
        Handle process(pi.hProcess), thread(pi.hThread);
        std::wstring name = L"Local\\QuadRayWindow" + std::to_wstring(pi.dwProcessId);
        WindowStartup startup;
        Handle ready(CreateEventW(nullptr, TRUE, FALSE, name.c_str()));
        if (!ready.value || GetLastError() == ERROR_ALREADY_EXISTS ||
            !startup.attach(process.value, writer) || !startup.resume(thread.value)) {
            TerminateProcess(pi.hProcess, 1);
            throw Fault("WINDOW_SIGNAL");
        }
        HANDLE handles[] = {process.value, ready.value};
        DWORD first = WaitForMultipleObjects(2, handles, FALSE, attempt ? 120000 : 30000);
        if (first == WAIT_TIMEOUT && WaitForSingleObject(ready.value, 0) != WAIT_OBJECT_0) {
            // The project has not entered the menu or started a match.
            if (!TerminateProcess(process.value, 1) || WaitForSingleObject(process.value, 5000) != WAIT_OBJECT_0)
                throw Fault("WINDOW_TIMEOUT");
            if (attempt) throw Fault("WINDOW_TIMEOUT");
            continue;
        }
        if (first == WAIT_FAILED) throw Fault("WINDOW_SIGNAL");
        if (WaitForSingleObject(ready.value, 0) != WAIT_OBJECT_0) throw Fault("WINDOW_INIT");
        diagnostic(log, "MENU_READY");
#ifdef QR_EMBEDDED_CAREER
        diagnostic(log, "CAREER_WINDOW " + std::to_string(pi.dwProcessId));
#endif
        WaitForSingleObject(process.value, INFINITE);
        DWORD status = 1;
        if (!GetExitCodeProcess(process.value, &status)) throw Fault("WINDOW_STATUS");
#ifdef QR_EMBEDDED_CAREER
        // The extra bit preserves a preference only on the Faithful route.
        // Never reinterpret another renderer or failure as a fallback.
        const DWORD transition = status - career_exit;
        const DWORD request = transition & ~keep_path;
        if (status >= career_exit && request < combinations &&
            (!(transition & keep_path) || request % presets < presets / 4)) {
            diagnostic(log, "CAREER_HANDOFF");
            next = transition;
            break;
        }
#endif
        diagnostic(log, status ? "WINDOW_FAILURE" : "CLOSED");
        return static_cast<int>(status);
    }
#ifdef QR_EMBEDDED_CAREER
    } // Fresh session after the last window released all resources.
#else
    return 1;
#endif
}
} // namespace

int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
    bool testing = false;
    try {
        auto test = checks();
        testing = !test.empty() && test != L"--safe-video";
        auto app = location();
        CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
        auto root = storage(app);
        auto stem = L"launch-" + std::to_wstring(GetCurrentProcessId()) + L"-" + std::to_wstring(GetTickCount64());
        Handle log(CreateFileW((root / (stem + L".log")).c_str(), GENERIC_WRITE, FILE_SHARE_READ,
                               nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr));
        if (log.value == INVALID_HANDLE_VALUE) throw Fault("STATE_WRITE");
        try {
            return launch(app, root, test, log.value);
        } catch (const Fault &error) {
            diagnostic(log.value, error.what());
            throw;
        }
    } catch (const Fault &error) {
        if (std::string(error.what()) == "CANCELLED") return testing ? 2 : 0;
        auto message = std::string("Startup stopped (") + error.what() +
            "). Check the player files and private folder permissions, then try again.";
        if (std::string(error.what()) == "STATE_BUSY")
            message = "Another window is using this save folder. Close it before starting again.";
        if (!testing) MessageBoxA(nullptr, message.c_str(), "QuadRay Arena", MB_OK | MB_ICONERROR);
    } catch (...) {
        if (!testing) MessageBoxW(nullptr, L"Select a writable private folder and try again.",
                                  L"QuadRay Arena", MB_OK | MB_ICONERROR);
    }
    return 1;
}
