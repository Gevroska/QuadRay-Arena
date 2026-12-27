// SPDX-License-Identifier: GPL-2.0-or-later
// Private Windows launcher. Validate the paired player before loading any project code.
#include "desktop_inputs.hpp"
#include <shlobj.h>
#include <shellapi.h>
#include <map>
#include <string>
#include <player_hashes.h>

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
                       option == L"--campaign-test" || option == L"--path-quick" ||
                       option == L"--path-campaign" || option == L"--skirmish-test")) return option;
    if (count != 3 || (option != L"--verify" && option != L"--match-test") ||
        modes.empty() || modes.size() > 256 || modes.find_first_not_of(L"abcdefghijklmnopqrstuvwxyz,") != std::wstring::npos)
        throw Fault("ARGUMENT");
    return option + L" " + modes;
}

int launch(const fs::path &app, const fs::path &root, const std::wstring &test, HANDLE log) {
    diagnostic(log, "PREFLIGHT");
    // All profile banks and pins in this state directory have a single writer.
    const auto lockfile = root / L"player.lock";
    Handle writer(CreateFileW(lockfile.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                              OPEN_ALWAYS, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    if (writer.value == INVALID_HANDLE_VALUE)
        throw Fault(GetLastError() == ERROR_SHARING_VIOLATION ? "STATE_BUSY" : "STATE_WRITE");
    qr::input_detail::check_handle(writer.value, lockfile, false);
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
        command += L"--disable-crash-handler --audio-driver Dummy --log-file \"" +
                               trace.wstring() + L"\" -- " + test;
        if (!CreateProcessW((app / L"window.exe").c_str(), command.data(), nullptr, nullptr, FALSE,
                            CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED, env.data(), app.c_str(), &si, &pi))
            throw Fault("WINDOW_START");
        Handle process(pi.hProcess), thread(pi.hThread);
        std::wstring name = L"Local\\QuadRayWindow" + std::to_wstring(pi.dwProcessId);
        Handle ready(CreateEventW(nullptr, TRUE, FALSE, name.c_str()));
        // The window retains its copy until process exit, even if the launcher dies.
        HANDLE child_writer = nullptr;
        if (!ready.value || GetLastError() == ERROR_ALREADY_EXISTS ||
            !DuplicateHandle(GetCurrentProcess(), writer.value, pi.hProcess, &child_writer,
                             0, FALSE, DUPLICATE_SAME_ACCESS) ||
            ResumeThread(pi.hThread) == static_cast<DWORD>(-1)) {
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
        WaitForSingleObject(process.value, INFINITE);
        DWORD status = 1;
        if (!GetExitCodeProcess(process.value, &status)) throw Fault("WINDOW_STATUS");
        diagnostic(log, status ? "WINDOW_FAILURE" : "CLOSED");
        return static_cast<int>(status);
    }
    return 1;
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
