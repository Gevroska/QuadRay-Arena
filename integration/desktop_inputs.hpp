// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <bcrypt.h>
#include <zlib.h>
#include "appearance.hpp"
#include "catalog.hpp"
#include <algorithm>
#include <atomic>
#include <cstdint>
#include <filesystem>
#include <initializer_list>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace qr {

struct Fault : std::runtime_error {
    using std::runtime_error::runtime_error;
};

// A worker may borrow a flag for the duration of a call. It must restore
// the pointer before the flag expires or the thread accepts another job.
inline thread_local const std::atomic_bool *cancel_flag = nullptr;

inline void check_cancel() {
    if (cancel_flag && cancel_flag->load(std::memory_order_relaxed)) throw Fault("CANCELLED");
}

namespace input_detail {
using Path = std::filesystem::path;

struct Handle {
    HANDLE value;
    explicit Handle(HANDLE h) : value(h) {}
    Handle(const Handle &) = delete;
    Handle &operator=(const Handle &) = delete;
    ~Handle() { if (value != INVALID_HANDLE_VALUE) CloseHandle(value); }
};

inline int compare(const std::wstring &a, const std::wstring &b) {
    const int result = CompareStringOrdinal(a.c_str(), -1, b.c_str(), -1, TRUE);
    if (!result) throw Fault("ROOT_UNSAFE");
    return result;
}

inline bool device_name(std::wstring_view part) {
    auto stem = part.substr(0, part.find(L'.'));
    while (!stem.empty() && stem.back() == L' ') stem.remove_suffix(1);
    if (stem.size() < 3 || stem.size() > 7) return false;
    std::wstring name(stem);
    for (auto &c : name)
        if (c >= L'a' && c <= L'z') c -= L'a' - L'A';
    return name == L"CON" || name == L"PRN" || name == L"AUX" || name == L"NUL" ||
           name == L"CONIN$" || name == L"CONOUT$" ||
           (name.size() == 4 && (name.substr(0, 3) == L"COM" || name.substr(0, 3) == L"LPT") &&
            std::wstring_view(L"0123456789\u00b9\u00b2\u00b3").find(name[3]) != std::wstring_view::npos);
}

// Accept ordinary local drive paths only. Reject Win32 aliases, alternate
// streams and traversal before asking the OS to interpret any component.
inline Path local_path(const Path &path) {
    std::wstring s = path.native();
    std::replace(s.begin(), s.end(), L'/', L'\\');
    if (s.size() < 3 || s.size() >= MAX_PATH || s[1] != L':' || s[2] != L'\\' ||
        !((s[0] >= L'A' && s[0] <= L'Z') || (s[0] >= L'a' && s[0] <= L'z')))
        throw Fault("ROOT_UNSAFE");
    if (s.size() > 3 && s.back() == L'\\') s.pop_back();
    for (size_t start = 3; start < s.size();) {
        const auto end = s.find(L'\\', start);
        const auto part = std::wstring_view(s).substr(start, end - start);
        if (part.empty() || part.back() == L'.' || part.back() == L' ' || device_name(part) ||
            part.find_first_of(L":*?\"<>|") != std::wstring_view::npos ||
            std::any_of(part.begin(), part.end(), [](wchar_t c) { return c < 32; }))
            throw Fault("ROOT_UNSAFE");
        if (end == std::wstring::npos) break;
        start = end + 1;
    }
    return Path(s);
}

inline bool exists_at(const Path &file) {
    if (file.native().size() >= MAX_PATH) throw Fault("ROOT_UNSAFE");
    if (GetFileAttributesW(file.c_str()) != INVALID_FILE_ATTRIBUTES) return true;
    if (GetLastError() != ERROR_FILE_NOT_FOUND) throw Fault("ROOT_UNSAFE");
    return false;
}

inline void check_handle(HANDLE h, const Path &path, bool directory) {
    BY_HANDLE_FILE_INFORMATION info{};
    wchar_t final_path[MAX_PATH + 5];
    const char *error = directory ? "ROOT_UNSAFE" : "FILE_UNSAFE";
    if (h == INVALID_HANDLE_VALUE || GetFileType(h) != FILE_TYPE_DISK ||
        !GetFileInformationByHandle(h, &info) ||
        (info.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE)) ||
        bool(info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != directory ||
        (!directory && info.nNumberOfLinks != 1))
        throw Fault(error);
    const DWORD size = GetFinalPathNameByHandleW(h, final_path, MAX_PATH + 5, FILE_NAME_NORMALIZED);
    if (!size || size >= MAX_PATH + 5 ||
        compare(final_path, L"\\\\?\\" + path.native()) != CSTR_EQUAL)
        throw Fault(error);
}

inline Path checked_dir(const Path &dir) {
    const Path clean = local_path(dir);
    Path parent = clean.root_path();
    const UINT drive = GetDriveTypeW(parent.c_str());
    if (drive != DRIVE_FIXED && drive != DRIVE_REMOVABLE && drive != DRIVE_RAMDISK)
        throw Fault("ROOT_UNSAFE");
    auto check = [](const Path &p) {
        Handle h(CreateFileW(p.c_str(), FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
        check_handle(h.value, p, true);
        if (exists_at(p / L".git") || exists_at(p / L".stfolder"))
            throw Fault("ROOT_UNSAFE");
    };
    check(parent);
    for (const auto &part : clean.relative_path()) {
        parent /= part;
        check(parent);
    }
    return clean;
}

// Call only for a single leaf below a checked directory. Deny concurrent
// writes and deletion while reading the same handle we inspected.
struct Reader : Handle {
    explicit Reader(const Path &file) : Handle(CreateFileW(local_path(file).c_str(),
        GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
        FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_SEQUENTIAL_SCAN, nullptr)) {
        check_handle(value, file, false);
    }
    DWORD read(void *buffer, DWORD size) const {
        check_cancel();
        DWORD count = 0;
        if (!ReadFile(value, buffer, size, &count, nullptr)) throw Fault("FILE_READ");
        return count;
    }
    void seek(std::uint64_t position) const {
        check_cancel();
        LARGE_INTEGER offset{};
        offset.QuadPart = static_cast<LONGLONG>(position);
        if (!SetFilePointerEx(value, offset, nullptr, FILE_BEGIN)) throw Fault("FILE_READ");
    }
};

struct Sha256 {
    BCRYPT_ALG_HANDLE provider = nullptr;
    BCRYPT_HASH_HANDLE hash = nullptr;
    Sha256() = default;
    Sha256(const Sha256 &) = delete;
    Sha256 &operator=(const Sha256 &) = delete;
    ~Sha256() {
        if (hash) BCryptDestroyHash(hash);
        if (provider) BCryptCloseAlgorithmProvider(provider, 0);
    }
};

inline void start_hash(Sha256 &sha) {
    if (BCryptOpenAlgorithmProvider(&sha.provider, BCRYPT_SHA256_ALGORITHM, nullptr, 0) < 0 ||
        BCryptCreateHash(sha.provider, &sha.hash, nullptr, 0, nullptr, 0, 0) < 0)
        throw Fault("HASH_FAILED");
}

inline std::string finish_hash(Sha256 &sha) {
    UCHAR bytes[32];
    if (BCryptFinishHash(sha.hash, bytes, sizeof(bytes), 0) < 0) throw Fault("HASH_FAILED");
    constexpr char digits[] = "0123456789abcdef";
    std::string result;
    for (UCHAR byte : bytes) {
        result += digits[byte >> 4];
        result += digits[byte & 15];
    }
    return result;
}

// Independent read windows let us walk the central directory and cross-check
// local headers on the same handle. No member is written to disk.
namespace pk3 {
using Offset = std::uint64_t;

inline void require(bool valid) {
    if (!valid) throw Fault("INPUT_LAYOUT");
}

inline DWORD u16(const UCHAR *p) {
    return DWORD(p[0]) | (DWORD(p[1]) << 8);
}

inline DWORD u32(const UCHAR *p) {
    return u16(p) | (u16(p + 2) << 16);
}

struct Window {
    const Reader &reader;
    const Offset limit;
    const DWORD block;
    Offset start = 0;
    std::vector<UCHAR> bytes{};

    // Returned bytes remain valid until the next request on this window.
    UCHAR *at(Offset pos, DWORD length) {
        check_cancel();
        require(pos + length <= limit && length <= 2 * 65535);
        if (pos < start || pos + length > start + bytes.size()) {
            start = pos;
            bytes.resize(std::min<Offset>(limit - pos, std::max<DWORD>(length, block)));
            reader.seek(pos);
            if (reader.read(bytes.data(), static_cast<DWORD>(bytes.size())) != bytes.size())
                throw Fault("FILE_READ");
        }
        return bytes.data() + (pos - start);
    }
};

inline std::string_view name_at(Window &window, Offset pos, DWORD length, DWORD extra) {
    require(length != 0);
    const auto *p = window.at(pos, length + extra);
    const std::string_view name(reinterpret_cast<const char *>(p), length);
    require(name.find('\0') == std::string_view::npos);
    p += length;
    while (extra) {
        require(extra >= 4 && u16(p) != 1); // No ZIP64 extra fields.
        const DWORD size = 4 + u16(p + 2);
        require(size <= extra);
        p += size;
        extra -= size;
    }
    return name;
}

inline bool metadata(const UCHAR *p, DWORD crc, DWORD packed, DWORD raw) {
    return u32(p) == crc && u32(p + 4) == packed && u32(p + 8) == raw;
}

enum class Kind { ordinary, world, navigation };
constexpr DWORD world_header = 8 + 18 * 8;

inline bool matches(std::string_view name, std::string_view wanted) {
    if (name.size() != wanted.size()) return false;
    for (size_t i = 0; i < name.size(); ++i) {
        char c = name[i];
        if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
        if (c == '\\') c = '/';
        if (c != wanted[i]) return false;
    }
    return true;
}

inline void check_live_size(Kind kind, DWORD raw) {
    if (kind == Kind::world) require(raw >= world_header && raw < 80000000);
    if (kind == Kind::navigation) require(raw > 1024 && raw < 80000000);
}

// Inspection limits apply across the whole selection, before inflation.
struct Selection {
    bool live;
    bool world = false, navigation = false;
    Offset expanded = 0, compressed = 0;

    Kind include(std::string_view name, DWORD packed, DWORD raw) {
        constexpr Offset mib = 1024 * 1024;
        expanded += raw;
        compressed += packed;
        require(raw <= 512 * mib && expanded <= 16 * 1024 * mib &&
                (raw <= 16 * mib || raw <= Offset(packed) * 512));
        if (live && matches(name, "maps/campgrounds.bsp")) {
            require(!world);
            check_live_size(Kind::world, raw);
            world = true;
            return Kind::world;
        }
        if (live && matches(name, "maps/campgrounds.aas")) {
            require(!navigation);
            check_live_size(Kind::navigation, raw);
            navigation = true;
            return Kind::navigation;
        }
        return Kind::ordinary;
    }
};

inline void check_header(Kind kind, const UCHAR *data, DWORD raw) {
    if (kind == Kind::ordinary) return;
    const std::string_view tag(reinterpret_cast<const char *>(data), 4);
    if (kind == Kind::navigation) {
        require(tag == "EAAS" && u32(data + 4) == 5);
        return;
    }
    require(tag == "IBSP" && u32(data + 4) == 47);
    // Match the public directory checks. Slot 17 is opaque, including
    // when nonempty. Only its range and record stride are checked.
    constexpr DWORD strides[] = {1, 72, 16, 36, 48, 4, 4, 40, 12, 8, 44, 4, 72, 104,
                                 128 * 128 * 3, 8, 1, 128};
    std::vector<std::pair<Offset, Offset>> ranges;
    for (DWORD i = 0; i < 18; ++i) {
        const Offset start = u32(data + 8 + 8 * i);
        const DWORD length = u32(data + 12 + 8 * i);
        require(start % 4 == 0 && start + length <= raw && length % strides[i] == 0 &&
                (start >= world_header || (!start && !length)));
        if (i == 4 || i == 7 || i == 13) require(length != 0);
        if (length) ranges.emplace_back(start, start + length);
    }
    std::sort(ranges.begin(), ranges.end());
    for (size_t i = 1; i < ranges.size(); ++i)
        require(ranges[i - 1].second <= ranges[i].first);
}

struct Member {
    Offset offset, data, stop;
    DWORD method, packed, raw, crc;
    Kind kind;
    int descriptor, preview;
    std::string *portrait;
    std::string *digest = nullptr;
};

using Scripts = std::vector<std::pair<std::string, std::string>>;
using MemberDigests = std::vector<std::pair<std::string, std::string>>;

inline Kind digest_kind(std::string_view path) {
    if (path == "vm/qagame.qvm" || path == "vm/cgame.qvm") return Kind::ordinary;
    require(path.size() > 9 && path.substr(0, 5) == "maps/" &&
            catalog_detail::skirmish_map(path.substr(5, path.size() - 9)) &&
            catalog_detail::lower(path) == path);
    const auto extension = path.substr(path.size() - 4);
    require(extension == ".bsp" || extension == ".aas");
    return extension == ".bsp" ? Kind::world : Kind::navigation;
}

// The catalog worker walks packages in mount order. Keep the first occurrence
// per virtual name, including a tombstone for a shadowing oversized member.
// No filesystem lookup or output path is derived from these strings.
struct Previews {
    static constexpr DWORD max_bytes = 512 * 1024;
    static constexpr DWORD budget = 8 * 1024 * 1024;
    DWORD reserved = 0;
    Scripts entries;
    std::vector<bool> ambiguous;
    size_t package_start = 0;

    void begin_package() { package_start = entries.size(); }

    int include(std::string_view name, DWORD length) {
        if (name.size() < 16 || name.size() > 63 ||
            !matches(name.substr(0, 11), "levelshots/")) return -1;
        const auto ext = name.substr(name.size()-4);
        if (!matches(ext, ".jpg") && !matches(ext, ".tga")) return -1;
        if (!catalog_detail::skirmish_map(name.substr(11, name.size()-15))) return -1;
        const auto key = catalog_detail::lower(name.substr(11));
        for (size_t i = 0; i < entries.size(); ++i) {
            if (entries[i].first != key) continue;
            // A second spelling in the same archive has no unique winner.
            if (i >= package_start) ambiguous[i] = true;
            return -1;
        }
        if (entries.size() >= 128) return -1;
        entries.emplace_back(key, "");
        ambiguous.push_back(false);
        if (!length || length > max_bytes || length > budget - reserved) return -1;
        reserved += length;
        return static_cast<int>(entries.size()-1);
    }

    const std::string *find(std::string_view map) const {
        for (const auto ext : {".tga", ".jpg"}) {
            for (size_t i = 0; i < entries.size(); ++i) {
                if (ambiguous[i]) continue;
                const auto &entry = entries[i];
                const auto &key = entry.first;
                if (key.size() == map.size()+4 && key.compare(map.size(), 4, ext) == 0 &&
                    matches(map, std::string_view(key).substr(0, map.size())) && !entry.second.empty())
                    return &entry.second;
            }
        }
        return nullptr;
    }
};

// Collect bounded arena descriptors in central directory order. Mount order
// is supplied by the caller. Never treat a virtual name as a disk path.
inline int script(Scripts *scripts, std::string_view name, DWORD length, bool with_bots) {
    if (!scripts || name.size() < 13 || !matches(name.substr(0, 8), "scripts/")) return -1;
    const bool arena = matches(name, "scripts/arenas.txt") || matches(name.substr(name.size()-6), ".arena");
    const bool bot = matches(name, "scripts/bots.txt") || matches(name.substr(name.size()-4), ".bot");
    if (!arena && !(with_bots && bot)) return -1;
    require(length < 8192 && name.size() < 128 && scripts->size() < 256);
    std::string key(name);
    for (char &c : key) {
        if (c >= 'A' && c <= 'Z') c += 'a'-'A';
        if (c == '\\') c = '/';
    }
    for (const auto &entry : *scripts) if (entry.first == key) return -1;
    scripts->emplace_back(key, "");
    return static_cast<int>(scripts->size()-1);
}

struct Inflater {
    z_stream stream{};
    Inflater() { require(inflateInit2(&stream, -MAX_WBITS) == Z_OK); }
    ~Inflater() { inflateEnd(&stream); }
    Inflater(const Inflater &) = delete;
    Inflater &operator=(const Inflater &) = delete;
};

constexpr DWORD block_bytes = 64 * 1024;

inline void verify_member(Window &input, const Member &m, UCHAR *output, std::string *text = nullptr) {
    Sha256 sha;
    if (m.digest) start_hash(sha);
    DWORD remaining = m.packed, written = 0;
    uLong crc = crc32(0, Z_NULL, 0);
    UCHAR prefix[world_header]{};
    const DWORD keep = m.kind == Kind::world ? world_header : (m.kind == Kind::navigation ? 8 : 0);
    auto consume = [&](UCHAR *bytes, DWORD count) {
        require(count <= m.raw - written);
        if (written < keep)
            std::copy_n(bytes, std::min<DWORD>(count, keep - written), prefix + written);
        if (text) text->append(reinterpret_cast<const char *>(bytes), count);
        if (m.digest && count && BCryptHashData(sha.hash, bytes, count, 0) < 0)
            throw Fault("HASH_FAILED");
        crc = crc32(crc, bytes, count);
        written += count;
    };
    auto read = [&](DWORD count) {
        auto *bytes = input.at(m.data + m.packed - remaining, count);
        remaining -= count;
        return bytes;
    };
    if (m.method == 0) {
        while (remaining) {
            const DWORD count = std::min<DWORD>(remaining, block_bytes);
            consume(read(count), count);
        }
    } else {
        Inflater inflater;
        auto &z = inflater.stream;
        for (;;) {
            check_cancel();
            if (!z.avail_in && remaining) {
                z.avail_in = std::min<DWORD>(remaining, block_bytes);
                z.next_in = read(z.avail_in);
            }
            const auto before = z.avail_in;
            z.next_out = output;
            z.avail_out = block_bytes;
            const int result = inflate(&z, Z_NO_FLUSH);
            const DWORD produced = block_bytes - z.avail_out;
            consume(output, produced);
            if (result == Z_STREAM_END) {
                require(!remaining && !z.avail_in);
                break;
            }
            require(result == Z_OK && (produced || before != z.avail_in));
        }
    }
    require(written == m.raw && crc == m.crc);
    check_header(m.kind, prefix, m.raw);
    if (m.digest) *m.digest = finish_hash(sha);
}

// Standard single-disk ZIP. Establish disjoint member ranges and expansion
// bounds before reading stored bytes or inflating raw DEFLATE streams.
// Borrow the caller's requests exclusively for this call. Keep results local
// until all members pass and the reader has returned to the start.
inline void validate(const Reader &reader, Selection &selection, Scripts *scripts = nullptr,
                     bool with_bots = false, Previews *previews = nullptr,
                     AppearanceCatalog *looks = nullptr, MemberDigests *digests = nullptr) {
    struct Pending {
        Kind kind;
        bool found;
        std::string value;
    } pending[4]{};
    if (digests) {
        for (auto &entry : *digests) entry.second.clear();
        require(!scripts && !previews && !looks && !digests->empty() && digests->size() <= 4);
        for (size_t j = 0; j < digests->size(); ++j) {
            const auto &path = (*digests)[j].first;
            pending[j].kind = digest_kind(path);
            for (size_t k = 0; k < j; ++k) require((*digests)[k].first != path);
        }
    }
    if (previews) previews->begin_package();
    if (looks) looks->begin_package();
    LARGE_INTEGER size{};
    if (!GetFileSizeEx(reader.value, &size)) throw Fault("FILE_READ");
    require(size.QuadPart >= 22 && size.QuadPart <= 0xffffffffLL);
    const Offset end = static_cast<Offset>(size.QuadPart);
    Window central{reader, end, 65536};
    const DWORD tail_size = static_cast<DWORD>(std::min<Offset>(end, 65535 + 22));
    const auto *tail = central.at(end - tail_size, tail_size);
    DWORD i = tail_size - 22;
    while (u32(tail + i) != 0x06054b50 || i + 22 + u16(tail + i + 20) != tail_size) {
        require(i != 0);
        --i;
    }
    const auto *eocd = tail + i;
    const DWORD entries = u16(eocd + 10);
    const Offset directory = u32(eocd + 16);
    const Offset directory_end = end - tail_size + i;
    require(u32(eocd + 4) == 0 && u16(eocd + 8) == entries && entries && entries < 65535 &&
            directory + u32(eocd + 12) == directory_end && u32(eocd + 12) >= 46 * entries);
    Window local{reader, directory, 4096};
    std::vector<Member> members;
    members.reserve(entries);
    Offset pos = directory;
    bool content = false;
    for (DWORD n = 0; n < entries; ++n) {
        require(pos + 46 <= directory_end);
        const auto *c = central.at(pos, 46);
        const DWORD flags = u16(c + 8), method = u16(c + 10);
        const DWORD crc = u32(c + 16), packed = u32(c + 20), raw = u32(c + 24);
        const DWORD length = u16(c + 28), extra = u16(c + 30), comment = u16(c + 32);
        const Offset offset = u32(c + 42);
        require(u32(c) == 0x02014b50 && u16(c + 34) == 0 && !(flags & ~0x080eu) &&
                packed != 0xffffffffu && raw != 0xffffffffu &&
                ((method == 0 && packed == raw) || (method == 8 && packed >= 2)));
        pos += 46 + length + extra + comment;
        require(pos <= directory_end);
        const auto name = name_at(central, pos - length - extra - comment, length, extra);
        if (raw && name.back() != '/' && name.back() != '\\') content = true;

        const auto *h = local.at(offset, 30);
        const DWORD local_extra = u16(h + 28);
        const bool descriptor = (flags & 8) != 0;
        require(u32(h) == 0x04034b50 && u16(h + 6) == flags && u16(h + 8) == method &&
                u16(h + 26) == length && (metadata(h + 14, crc, packed, raw) ||
                (descriptor && metadata(h + 14, 0, 0, 0))));
        require(name_at(local, offset + 30, length, local_extra) == name);
        const Offset data = offset + 30 + length + local_extra;
        Offset stop = data + packed;
        if (descriptor) {
            // An unsigned descriptor's CRC can equal the optional signature.
            const auto *fields = local.at(stop, 12);
            if (!metadata(fields, crc, packed, raw)) {
                require(u32(fields) == 0x08074b50);
                stop += 4;
                require(metadata(local.at(stop, 12), crc, packed, raw));
            }
            stop += 12;
        }
        require(stop <= directory);
        members.push_back({offset, data, stop, method, packed, raw, crc, selection.include(name, packed, raw),
                           script(scripts, name, raw, with_bots),
                           previews ? previews->include(name, raw) : -1,
                           looks ? looks->include(name, raw) : nullptr});
        if (digests) {
            for (size_t j = 0; j < digests->size(); ++j) {
                const auto &path = (*digests)[j].first;
                if (!matches(name, path)) continue;
                auto &slot = pending[j];
                require(raw && !slot.found);
                slot.found = true;
                if (selection.live && slot.kind != Kind::ordinary) {
                    require(name == path);
                    check_live_size(slot.kind, raw);
                    members.back().kind = slot.kind;
                }
                members.back().digest = &slot.value;
                break;
            }
        }
    }
    require(content && pos == directory_end);
    require(selection.expanded <= 16 * 1024 * 1024 || selection.expanded <= selection.compressed * 512);
    std::sort(members.begin(), members.end(), [](const Member &a, const Member &b) {
        return a.offset < b.offset;
    });
    Offset next = 0;
    for (const auto &member : members) {
        require(member.offset == next);
        next = member.stop;
    }
    require(next == directory);
    Window input{reader, directory, block_bytes};
    std::vector<UCHAR> output(block_bytes);
    for (const auto &member : members) {
        if (member.portrait)
            verify_member(input, member, output.data(), member.portrait);
        else if (member.preview >= 0)
            verify_member(input, member, output.data(), &previews->entries.at(member.preview).second);
        else if (!scripts) verify_member(input, member, output.data());
        else if (member.descriptor >= 0)
            verify_member(input, member, output.data(), &scripts->at(member.descriptor).second);
    }
    reader.seek(0);
    if (digests)
        for (size_t j = 0; j < digests->size(); ++j)
            (*digests)[j].second.swap(pending[j].value);
}
} // namespace pk3

inline std::string digest(const Path &file, bool archive, pk3::Selection *selecting = nullptr) {
    check_cancel();
    Reader reader(file);
    if (selecting) pk3::validate(reader, *selecting);
    Sha256 sha;
    start_hash(sha);
    constexpr DWORD chunk = 256 * 1024;
    std::vector<UCHAR> buffer(chunk);
    bool empty = true;
    while (const DWORD count = reader.read(buffer.data(), chunk)) {
        empty = false;
        if (BCryptHashData(sha.hash, buffer.data(), count, 0) < 0) throw Fault("HASH_FAILED");
    }
    if (archive && empty) throw Fault("INPUT_LAYOUT");
    return finish_hash(sha);
}

// The input validator supplies canonical lines. Exclude the installation path
// so moving an unchanged installation preserves its campaign progress.
inline std::string campaign_key(const std::string &verified) {
    const auto first = verified.find('\n');
    const auto second = verified.find('\n', first + 1);
    if (first == std::string::npos || second == std::string::npos ||
        verified.size() > 16384 || second + 1 >= verified.size()) throw Fault("INPUT_RECORD");
    std::string material = verified.substr(0, first + 1) + verified.substr(second + 1);
    Sha256 sha;
    start_hash(sha);
    if (BCryptHashData(sha.hash, reinterpret_cast<PUCHAR>(material.data()),
                       static_cast<ULONG>(material.size()), 0) < 0) throw Fault("HASH_FAILED");
    return finish_hash(sha);
}

inline std::vector<Path> packages(const Path &root, int mode) {
    const Path base = checked_dir(root / L"baseq3");
    std::vector<Path> files;
    try {
        if (mode == 1) {
            bool found = false;
            for (const auto &entry : std::filesystem::directory_iterator(root)) {
                check_cancel();
                if (found || compare(entry.path().filename().native(), L"baseq3") != CSTR_EQUAL)
                    throw Fault("INPUT_LAYOUT");
                found = true;
            }
            if (!found) throw Fault("INPUT_LAYOUT");
        }
        for (const auto &entry : std::filesystem::directory_iterator(base)) {
            check_cancel();
            const Path &item = entry.path();
            if (mode == 3 && compare(item.extension().native(), L".pk3") != CSTR_EQUAL) continue;
            files.push_back(item);
            if (files.size() > 9) throw Fault("INPUT_LAYOUT");
        }
    } catch (const std::filesystem::filesystem_error &) {
        throw Fault("INPUT_LAYOUT");
    }
    if (files.size() != (mode == 1 ? 9u : 2u)) throw Fault("INPUT_LAYOUT");
    std::sort(files.begin(), files.end(), [](const Path &a, const Path &b) {
        return compare(a.native(), b.native()) == CSTR_LESS_THAN;
    });
    if (mode == 1) {
        for (size_t i = 0; i < files.size(); ++i)
            if (compare(files[i].filename().native(), L"pak" + std::to_wstring(i) + L".pk3") != CSTR_EQUAL)
                throw Fault("INPUT_LAYOUT");
    } else if (compare(files[0].native(), files[1].native()) == CSTR_EQUAL) {
        throw Fault("INPUT_LAYOUT");
    }
    return files;
}

inline void separate(const Path &a, const Path &b) {
    auto contains = [](const std::wstring &root, const std::wstring &candidate) {
        const size_t n = root.size();
        return n <= candidate.size() && (n == candidate.size() || n == 3 || candidate[n] == L'\\') &&
               compare(root, candidate.substr(0, n)) == CSTR_EQUAL;
    };
    if (contains(a.native(), b.native()) || contains(b.native(), a.native()))
        throw Fault("INPUT_OVERLAP");
}

// Private UTF-8, no BOM. Every line ends in LF, including the last one.
// Header, absolute installation root, then one lowercase SHA-256, ASCII
// space and exact leaf name per archive in case-insensitive ordinal order.
inline Path record(const Path &state, int mode) {
    return state / (mode == 1 ? L"classic-inputs.v1" : L"live-inputs.v1");
}

inline std::string header(int mode) {
    return "QR_INPUTS_V1 " + std::to_string(mode) + "\n";
}

inline std::string utf8(const Path &path) {
    char bytes[MAX_PATH * 4];
    const int size = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, path.c_str(),
        static_cast<int>(path.native().size()), bytes, sizeof(bytes), nullptr, nullptr);
    if (!size) throw Fault("INPUT_RECORD");
    return std::string(bytes, size);
}

inline Path pin_root(int mode, const std::string &text) {
    if (text.size() >= 16384) throw Fault("INPUT_RECORD");
    const std::string prefix = header(mode);
    const size_t end = text.find('\n', prefix.size());
    if (text.compare(0, prefix.size(), prefix) || end == std::string::npos ||
        text.back() != '\n' || text.find_first_of("\r\0", 0, 2) != std::string::npos)
        throw Fault("INPUT_RECORD");
    const std::string name = text.substr(prefix.size(), end - prefix.size());
    wchar_t root[MAX_PATH];
    const int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, name.data(),
        static_cast<int>(name.size()), root, MAX_PATH);
    if (!size) throw Fault("INPUT_RECORD");
    return local_path(Path(std::wstring(root, size)));
}

inline Path recorded_root(const Path &file, int mode, std::string &text) {
    if (!exists_at(file)) throw Fault("INPUT_MISSING");
    Reader reader(file);
    char buffer[16384];
    const DWORD count = reader.read(buffer, sizeof(buffer));
    if (count == sizeof(buffer) || reader.read(buffer + count, 1)) throw Fault("INPUT_RECORD");
    text.assign(buffer, count);
    return pin_root(mode, text);
}

inline void check_roots(const Path &home, const Path &root, int mode) {
    separate(home, root);
    const int other_mode = mode == 1 ? 3 : 1;
    const Path other = record(home, other_mode);
    if (exists_at(other)) {
        std::string unused;
        const Path sibling = recorded_root(other, other_mode, unused);
        separate(home, sibling);
        separate(root, sibling);
    }
}

inline void save(const Path &file, const std::string &text) {
    check_cancel();
    if (exists_at(file)) {
        Reader existing(file);
    }
    const auto temp = local_path(Path(file.native() + L"." + std::to_wstring(GetCurrentProcessId()) + L".tmp"));
    check_cancel();
    {
        Handle out(CreateFileW(temp.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW,
            FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
        if (out.value == INVALID_HANDLE_VALUE) throw Fault("INPUT_WRITE");
        DWORD count = 0;
        if (!WriteFile(out.value, text.data(), static_cast<DWORD>(text.size()), &count, nullptr) ||
            count != text.size() || !FlushFileBuffers(out.value)) {
            CloseHandle(out.value);
            out.value = INVALID_HANDLE_VALUE;
            DeleteFileW(temp.c_str());
            throw Fault("INPUT_WRITE");
        }
    }
    try {
        check_cancel();
        if (!MoveFileExW(temp.c_str(), file.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
            throw Fault("INPUT_WRITE");
    } catch (...) {
        DeleteFileW(temp.c_str());
        throw;
    }
}
} // namespace input_detail

inline void safe_root(const std::filesystem::path &dir) {
    input_detail::checked_dir(dir);
}

// Windows graphics components use the profile-relative local cache even
// with LOCALAPPDATA set. Create each parent below the checked private root
// before starting the child. Never follow a redirect or replace a file.
inline void prepare_local_cache(const std::filesystem::path &root) {
    const auto base = input_detail::checked_dir(root);
    const auto ensure = [&](std::initializer_list<const wchar_t *> parts) {
        auto parent = base;
        for (const auto *part : parts) {
            const auto child = input_detail::local_path(parent / part);
            if (!CreateDirectoryW(child.c_str(), nullptr) && GetLastError() != ERROR_ALREADY_EXISTS)
                throw Fault("STATE_WRITE");
            parent = input_detail::checked_dir(child);
        }
    };
    ensure({L"AppData", L"Local"});
    // Godot opens this directory during renderer startup, before any scripts.
    ensure({L"Godot", L"app_userdata", L"QuadRay Arena", L"shader_cache"});
}

inline void verify_file(const std::filesystem::path &file, const std::string &hex) {
    check_cancel();
    if (!file.has_filename()) throw Fault("FILE_UNSAFE");
    const auto clean = input_detail::local_path(file);
    safe_root(clean.parent_path());
    if (hex.size() != 64) throw Fault("FILE_HASH");
    auto expected = hex;
    for (auto &c : expected)
        if (c >= 'A' && c <= 'F') c += 'a' - 'A';
    if (input_detail::digest(clean, false) != expected) throw Fault("FILE_HASH");
}

// Only pass the unmodified private text returned by inputs for this session.
// Recheck roots and names before saving. The worker already hashed the
// files, which the caller must keep stable through commit and gameplay.
inline void commit_pin(const std::filesystem::path &state, int mode, const std::string &text) {
    using namespace input_detail;
    check_cancel();
    if (mode != 1 && mode != 3) throw Fault("INPUT_MODE");
    const Path home = checked_dir(state);
    const Path root = checked_dir(pin_root(mode, text));
    check_roots(home, root, mode);
    const std::string prefix = header(mode) + utf8(root) + "\n";
    if (text.compare(0, prefix.size(), prefix)) throw Fault("INPUT_RECORD");
    size_t pos = prefix.size();
    for (const auto &item : packages(root, mode)) {
        const auto suffix = " " + utf8(item.filename()) + "\n";
        if (pos + 64 > text.size() || text.find_first_not_of("0123456789abcdef", pos) != pos + 64 ||
            text.compare(pos + 64, suffix.size(), suffix))
            throw Fault("INPUT_RECORD");
        pos += 64 + suffix.size();
    }
    if (pos != text.size()) throw Fault("INPUT_RECORD");
    save(record(home, mode), text);
}

// Blocking preflight. The caller serializes selections, provides private
// writable state and keeps all directories and files stable through use.
// Returned paths own their storage. No handles survive the call. A pin
// detects changes since selection. It cannot authenticate an installation.
// A pending output defers writing until commit_pin after successful startup.
inline std::vector<std::filesystem::path> inputs(const std::filesystem::path &state, int mode,
                                               const std::filesystem::path &selection = {},
                                               std::string *pending = nullptr,
                                               std::string *verified_text = nullptr) {
    using namespace input_detail;
    if (pending) pending->clear();
    check_cancel();
    if (mode != 1 && mode != 3) throw Fault("INPUT_MODE");
    const Path home = checked_dir(state);
    const Path file = record(home, mode);
    std::string previous;
    const Path root = checked_dir(selection.empty() ? recorded_root(file, mode, previous) : selection);
    check_roots(home, root, mode);
    const auto files = packages(root, mode);
    pk3::Selection inspection{mode == 3};
    std::string current = header(mode) + utf8(root) + "\n";
    for (const auto &item : files)
        current += digest(item, true, selection.empty() ? nullptr : &inspection) +
                   " " + utf8(item.filename()) + "\n";
    check_cancel();
    if (selection.empty()) {
        if (current != previous) throw Fault("INPUT_CHANGED");
    } else {
        if (inspection.live) pk3::require(inspection.world && inspection.navigation);
        if (pending) *pending = current;
        else save(file, current);
    }
    if (verified_text) *verified_text = current;
    return files;
}

} // namespace qr
