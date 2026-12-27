// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "desktop_inputs.hpp"
#include <wincrypt.h>
#include <cstdio>
#include <memory>
#include <set>
#include <sstream>

namespace desktop::demos {
namespace detail {
namespace input = qr::input_detail;
using input::Path;
using input::Reader;

inline void require(bool condition) {
    if (!condition) throw qr::Fault("DEMO_INVALID");
}

inline bool hex(std::string_view text) {
    return text.find_first_not_of("0123456789abcdef") == std::string_view::npos;
}

inline bool fingerprint(const std::string &text) {
    return text.size() == 64 && hex(text);
}

inline void check_protocol(int protocol) {
    if (protocol != 68 && protocol != 71) throw qr::Fault("DEMO_VERSION");
}

inline std::string new_id() {
    SYSTEMTIME now{};
    GetSystemTime(&now);
    char timestamp[32];
    if (std::snprintf(timestamp, sizeof(timestamp), "%04d%02d%02d%02d%02d%02d-",
                      now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond) != 15)
        throw qr::Fault("DEMO_WRITE");
    UCHAR random[8];
    if (BCryptGenRandom(nullptr, random, sizeof(random), BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0)
        throw qr::Fault("DEMO_WRITE");
    std::string id(timestamp);
    for (auto byte : random) {
        id += "0123456789abcdef"[byte >> 4];
        id += "0123456789abcdef"[byte & 15];
    }
    return id;
}

// Missing storage is an empty library. Only saving may create directories.
inline Path directory(const Path &root, int mode, bool create) {
    require(mode >= 1 && mode <= 3);
    auto dir = input::checked_dir(root);
    for (const auto &part : {Path(L"demos"), Path(std::to_wstring(mode))}) {
        const auto child = input::local_path(dir / part);
        if (!input::exists_at(child)) {
            if (!create) return {};
            if (!CreateDirectoryW(child.c_str(), nullptr) && GetLastError() != ERROR_ALREADY_EXISTS)
                throw qr::Fault("DEMO_WRITE");
        }
        qr::safe_root(child);
        dir = child;
    }
    return dir;
}

inline Path demo(const Path &dir, const std::string &name, int protocol) {
    return dir / (name + ".dm_" + std::to_string(protocol));
}

inline DWORD size_bytes(const Reader &reader) {
    LARGE_INTEGER size{};
    require(GetFileSizeEx(reader.value, &size) && size.QuadPart >= 26 &&
            size.QuadPart <= 512LL * 1024 * 1024);
    return static_cast<DWORD>(size.QuadPart);
}

// Only the recorder supplies the gamestate. The engine owns decoding of
// compressed messages. Check framing, two or more records and exact EOF.
inline std::string inspect(const Path &path, const Reader &reader) {
    const DWORD size = size_bytes(reader);
    input::pk3::Window window{reader, size, 65536};
    DWORD offset = 0, records = 0;
    for (;;) {
        require(size - offset >= 8);
        const auto *header = window.at(offset, 8);
        const DWORD sequence = input::pk3::u32(header);
        const DWORD length = input::pk3::u32(header + 4);
        offset += 8;
        if (sequence == 0xffffffffu && length == 0xffffffffu) {
            require(records >= 2 && offset == size);
            break;
        }
        require(sequence <= 0x7fffffffu && length && length <= 16384 && length <= size - offset);
        offset += length;
        ++records;
    }
    reader.seek(0);
    return input::digest(path, false);
}

// Roll back only our own open file on failure, even if a path has changed.
// The receipt is written last. Interrupted saves without it cannot be played.
struct Output : input::Handle {
    bool committed = false;
    explicit Output(const Path &path) : Handle(CreateFileW(input::local_path(path).c_str(),
        GENERIC_READ | GENERIC_WRITE | DELETE, 0, nullptr, CREATE_NEW,
        FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, nullptr)) {
        if (value == INVALID_HANDLE_VALUE) throw qr::Fault("DEMO_WRITE");
    }
    ~Output() {
        if (!committed) {
            FILE_DISPOSITION_INFO removal{TRUE};
            SetFileInformationByHandle(value, FileDispositionInfo, &removal, sizeof(removal));
        }
    }
    void write(const void *data, DWORD size) const {
        qr::check_cancel();
        DWORD written = 0;
        if (!WriteFile(value, data, size, &written, nullptr) || written != size)
            throw qr::Fault("DEMO_WRITE");
    }
    void flush(const Path &path) const {
        input::check_handle(value, path, false);
        if (!FlushFileBuffers(value)) throw qr::Fault("DEMO_WRITE");
    }
    void copy(const Path &path, const Reader &source, const std::string &expected) const {
        input::check_handle(value, path, false);
        constexpr DWORD chunk = 256 * 1024;
        std::vector<UCHAR> buffer(chunk);
        while (const DWORD count = source.read(buffer.data(), chunk))
            write(buffer.data(), count);
        flush(path);
        // Read back through the exclusive handle before allowing any consumer.
        if (!SetFilePointerEx(value, LARGE_INTEGER{}, nullptr, FILE_BEGIN))
            throw qr::Fault("DEMO_WRITE");
        input::Sha256 sha;
        input::start_hash(sha);
        for (;;) {
            qr::check_cancel();
            DWORD count = 0;
            if (!ReadFile(value, buffer.data(), chunk, &count, nullptr))
                throw qr::Fault("DEMO_WRITE");
            if (!count) break;
            if (BCryptHashData(sha.hash, buffer.data(), count, 0) < 0)
                throw qr::Fault("DEMO_WRITE");
        }
        if (input::finish_hash(sha) != expected) throw qr::Fault("DEMO_WRITE");
    }
};

struct Blob {
    DATA_BLOB data{};
    Blob() = default;
    Blob(const Blob &) = delete;
    Blob &operator=(const Blob &) = delete;
    ~Blob() { LocalFree(data.pbData); }
};

struct Receipt {
    int protocol = 0;
    std::string key, hash;

    std::string encode(int mode, const std::string &id) const {
        return "QR_DEMO_V1 " + std::to_string(mode) + " " + id + " " +
               std::to_string(protocol) + " " + key + " " + hash + "\n";
    }
};

// Current-user DPAPI is a local trust boundary. Code running as this same
// user can also protect data. The host must never expose an import action.
inline void protect(Output &out, const Path &path, std::string text) {
    DATA_BLOB plain{static_cast<DWORD>(text.size()), reinterpret_cast<BYTE *>(text.data())};
    Blob sealed;
    input::check_handle(out.value, path, false);
    if (!CryptProtectData(&plain, nullptr, nullptr, nullptr, nullptr,
                          CRYPTPROTECT_UI_FORBIDDEN, &sealed.data))
        throw qr::Fault("DEMO_WRITE");
    out.write(sealed.data.pbData, sealed.data.cbData);
    out.flush(path);
}

inline Receipt receipt(const Path &dir, int mode, const std::string &id) {
    Reader reader(dir / (id + ".receipt"));
    BYTE buffer[4096];
    const DWORD size = reader.read(buffer, sizeof(buffer));
    require(size && size < sizeof(buffer) && !reader.read(buffer + size, 1));
    DATA_BLOB sealed{size, buffer};
    Blob plain;
    require(CryptUnprotectData(&sealed, nullptr, nullptr, nullptr, nullptr,
                               CRYPTPROTECT_UI_FORBIDDEN, &plain.data) && plain.data.cbData);
    const std::string text(reinterpret_cast<const char *>(plain.data.pbData), plain.data.cbData);
    std::istringstream fields(text);
    Receipt entry;
    std::string version, stored_id;
    int stored_mode;
    require(bool(fields >> version >> stored_mode >> stored_id >> entry.protocol >> entry.key >> entry.hash));
    require(stored_mode == mode && stored_id == id && fingerprint(entry.key) && fingerprint(entry.hash));
    if (version != "QR_DEMO_V1") throw qr::Fault("DEMO_VERSION");
    check_protocol(entry.protocol);
    require(entry.encode(mode, id) == text);
    return entry;
}

template<class Work>
inline auto checked(Work work) {
    qr::check_cancel();
    try {
        return work();
    } catch (const qr::Fault &error) {
        const std::string_view code(error.what());
        if (code == "CANCELLED" || code == "DEMO_WRITE" || code == "DEMO_VERSION") throw;
        throw qr::Fault("DEMO_INVALID");
    } catch (const std::filesystem::filesystem_error &) {
        throw qr::Fault("DEMO_INVALID");
    }
}
} // namespace detail

inline bool valid_id(const std::string &id) {
    if (id.size() != 31 || id.find_first_not_of("0123456789") != 14 || id[14] != '-' ||
        !detail::hex(std::string_view(id).substr(15))) return false;
    auto digits = [&](size_t i) { return (id[i] - '0') * 10 + id[i+1] - '0'; };
    SYSTEMTIME time{};
    time.wYear = 100 * digits(0) + digits(2);
    time.wMonth = digits(4);
    time.wDay = digits(6);
    time.wHour = digits(8);
    time.wMinute = digits(10);
    time.wSecond = digits(12);
    FILETIME utc{};
    return SystemTimeToFileTime(&time, &utc) != FALSE;
}

// Blocking calls on any one worker. The host serializes access, keeps directories
// stable and owns the source and playback folder. No borrowed handles survive.
// Failures throw qr::Fault (DEMO_INVALID, DEMO_VERSION, DEMO_WRITE or CANCELLED).
// Save only a closed recording from this session, with the recorder's protocol.
inline std::string save(const std::filesystem::path &root, int mode, const std::string &key,
                        const std::filesystem::path &source, int protocol) {
    return detail::checked([&] {
        detail::require(mode >= 1 && mode <= 3 && detail::fingerprint(key) && source.has_filename());
        detail::check_protocol(protocol);
        const auto path = detail::input::local_path(source);
        qr::safe_root(path.parent_path());
        detail::Reader reader(path);
        const detail::Receipt entry{protocol, key, detail::inspect(path, reader)};
        const auto dir = detail::directory(root, mode, true);
        auto id = detail::new_id();
        const auto data = detail::demo(dir, id, protocol);
        const auto record = dir / (id + ".receipt");
        detail::Output copy(data);
        copy.copy(data, reader, entry.hash);
        detail::Output seal(record);
        detail::protect(seal, record, entry.encode(mode, id));
        qr::check_cancel();
        copy.committed = seal.committed = true;
        return id;
    });
}

// A menu scan verifies receipts and metadata. Defer full content checks until
// playback. UTC timestamps sort newest first with a stable tie break by ID.
inline std::vector<std::string> list(const std::filesystem::path &root, int mode) {
    return detail::checked([&] {
        std::set<std::string> ids;
        const auto dir = detail::directory(root, mode, false);
        if (dir.empty()) return std::vector<std::string>{};
        for (const auto &file : std::filesystem::directory_iterator(dir)) {
            qr::check_cancel();
            const auto leaf = file.path().filename().native();
            if (leaf.size() != 39 || leaf.compare(31, 8, L".receipt") ||
                std::any_of(leaf.begin(), leaf.end(), [](wchar_t c) { return c > 127; })) continue;
            const std::string id(leaf.begin(), leaf.begin() + 31);
            if (!valid_id(id) || (ids.size() == 256 && id <= *ids.begin())) continue;
            try {
                const auto entry = detail::receipt(dir, mode, id);
                detail::size_bytes(detail::Reader(detail::demo(dir, id, entry.protocol)));
                ids.insert(id);
                if (ids.size() > 256) ids.erase(ids.begin());
            } catch (const qr::Fault &error) {
                if (std::string_view(error.what()) == "CANCELLED") throw;
            }
        }
        qr::check_cancel();
        return std::vector<std::string>(ids.rbegin(), ids.rend());
    });
}

// The caller supplies a fresh, empty demos folder and retains it through playback.
// The desktop keeps the optional read lock until its child has stopped.
inline int prepare(const std::filesystem::path &root, int mode, const std::string &key,
                   const std::string &id, const std::filesystem::path &folder,
                   std::unique_ptr<qr::input_detail::Reader> *lock = nullptr) {
    return detail::checked([&] {
        detail::require(valid_id(id) && detail::fingerprint(key));
        const auto dir = detail::directory(root, mode, false);
        detail::require(!dir.empty());
        const auto entry = detail::receipt(dir, mode, id);
        if (entry.key != key) throw qr::Fault("DEMO_VERSION");
        const auto path = detail::demo(dir, id, entry.protocol);
        detail::Reader reader(path);
        detail::require(detail::inspect(path, reader) == entry.hash);
        const auto destination = detail::input::checked_dir(folder);
        if (!std::filesystem::is_empty(destination)) throw qr::Fault("DEMO_WRITE");
        const auto data = detail::demo(destination, "qrplay", entry.protocol);
        {
            detail::Output copy(data);
            copy.copy(data, reader, entry.hash);
            qr::check_cancel();
            copy.committed = true;
        }
        if (lock) {
            auto guard = std::make_unique<detail::Reader>(data);
            detail::require(detail::input::digest(data, false) == entry.hash);
            *lock = std::move(guard);
        }
        return entry.protocol;
    });
}

} // namespace desktop::demos
