# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the Windows demo store with synthetic records in the external lab."""
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "demo_store.hpp"
#include <wincrypt.h>
#include <fstream>
#include <iostream>
#include <iterator>
#include <memory>

namespace demos = desktop::demos;
namespace fs = std::filesystem;

// Verify Windows can open the protected receipt without exporting its contents.
static bool protected_receipt(const fs::path &file) {
    std::ifstream input(file, std::ios::binary);
    std::vector<BYTE> bytes{std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>()};
    DATA_BLOB blob{static_cast<DWORD>(bytes.size()), bytes.data()}, plain{};
    if (bytes.empty() || !CryptUnprotectData(&blob, nullptr, nullptr, nullptr, nullptr,
                                            CRYPTPROTECT_UI_FORBIDDEN, &plain)) return false;
    SecureZeroMemory(plain.pbData, plain.cbData);
    LocalFree(plain.pbData);
    return plain.cbData != 0;
}

static int locked_playback(const fs::path &root, int mode, const std::string &key, const std::string &id) {
    std::unique_ptr<qr::input_detail::Reader> lock;
    const int protocol = demos::prepare(root, mode, key, id, root / "play", &lock);
    if (!lock) throw qr::Fault("NO_LOCK");
    const auto target = root / "play" / ("qrplay.dm_" + std::to_string(protocol));
    {
        std::ifstream playback(target, std::ios::binary);
        char byte;
        if (!playback.get(byte)) throw qr::Fault("READ_BLOCKED");
    }
    // Close the extra reader before testing the host's lock in isolation.
    const HANDLE writer = CreateFileW(target.c_str(), GENERIC_WRITE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (writer != INVALID_HANDLE_VALUE) {
        CloseHandle(writer);
        throw qr::Fault("WRITE_ALLOWED");
    }
    if (GetLastError() != ERROR_SHARING_VIOLATION) throw qr::Fault("UNEXPECTED_WRITE_ERROR");
    if (DeleteFileW(target.c_str())) throw qr::Fault("DELETE_ALLOWED");
    lock.reset();
    if (!DeleteFileW(target.c_str())) throw qr::Fault("DELETE_BLOCKED");
    return protocol;
}

int main(int argc, char **argv) {
    if (argc != 7) return 1;
    const std::string action = argv[1], key = argv[3], id = argv[4];
    const int mode = std::stoi(argv[2]), protocol = std::stoi(argv[5]);
    const auto root = fs::current_path();
    const std::atomic_bool cancelled{std::string(argv[6]) == "cancel"};
    qr::cancel_flag = &cancelled;
    try {
        if (action == "save" || action == "batch") {
            const int count = action == "batch" ? 257 : 1;
            for (int i = 0; i < count; ++i)
                std::cout << demos::save(root, mode, key, root / "session", protocol) << '\n';
        } else if (action == "list") {
            for (const auto &item : demos::list(root, mode)) std::cout << item << '\n';
        } else if (action == "prepare") {
            std::cout << demos::prepare(root, mode, key, id, root / "play");
        } else if (action == "lock") {
            std::cout << locked_playback(root, mode, key, id);
        } else if (action == "valid") {
            std::cout << demos::valid_id(id);
        } else if (action == "protected") {
            std::cout << protected_receipt(root / "demos" / std::to_string(mode) / (id + ".receipt"));
        } else {
            throw qr::Fault("UNKNOWN");
        }
    } catch (const qr::Fault &error) {
        qr::cancel_flag = nullptr;
        std::cout << error.what();
        return 2;
    }
    qr::cancel_flag = nullptr;
}
"""

KEY = "0123456789abcdef" * 4
HEADER = struct.Struct("<ii")
END = HEADER.pack(-1, -1)


def record(sequence: int, payload: bytes) -> bytes:
    return HEADER.pack(sequence, len(payload)) + payload


# Only the outer framing matters here. No engine messages or game data.
FIRST = record(10, b"gamestate")
SECOND = record(11, b"packet")
DEMO = FIRST + SECOND + END


@unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                     "Needs Windows, an external lab and g++")
class DemoStoreTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        lab = prep.external("QUADRAY_LAB")
        temp = tempfile.TemporaryDirectory(dir=lab, prefix="demo-store-")
        cls.addClassCleanup(temp.cleanup)
        cls.work = Path(temp.name)
        cls.runner = cls.work / "check.exe"
        (cls.work / "check.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
        include = Path(__file__).resolve().parents[1] / "integration"
        env = dict(os.environ, TEMP=temp.name, TMP=temp.name, TMPDIR=temp.name)
        subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-O1",
                        "-I", include, "check.cpp", "-o", cls.runner, "-lcrypt32", "-lbcrypt", "-lz"],
                       cwd=cls.work, env=env, check=True, timeout=120)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=self.work)
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.source = self.root / "session"
        self.source.write_bytes(DEMO)
        self.store = self.root / "demos" / "1"
        self.play = self.root / "play"
        self.play.mkdir()

    def invoke(self, action, mode=1, key=KEY, item="", protocol=71, cancel=False, fault=None):
        result = subprocess.run([self.runner, action, str(mode), key, item, str(protocol),
                                 "cancel" if cancel else "run"],
                                cwd=self.root, capture_output=True, timeout=60)
        self.assertEqual(result.stderr, b"")
        lines = result.stdout.decode("ascii").splitlines()
        self.assertEqual(result.returncode, 2 if fault else 0, lines)
        if fault:
            self.assertEqual(lines, [fault])
        return lines

    def reject(self, item, fault="DEMO_INVALID", **options):
        self.invoke("prepare", item=item, fault=fault, **options)
        self.assertEqual(list(self.play.iterdir()), [])

    def test_round_trip_and_profile_switch(self):
        saved = {}
        for mode, protocol in ((1, 68), (2, 71), (3, 71)):
            self.assertEqual(self.invoke("list", mode), [])
            item, = self.invoke("save", mode, protocol=protocol)
            self.assertRegex(item, r"^[0-9]{14}-[0-9a-f]{16}$")
            self.assertEqual(self.invoke("valid", item=item), ["1"])
            self.assertEqual(self.invoke("protected", mode, item=item), ["1"])
            self.assertEqual(self.source.read_bytes(), DEMO)
            saved[mode] = item, protocol
        for mode, (item, protocol) in saved.items():
            self.assertEqual(self.invoke("list", mode), [item])
            self.assertEqual(self.invoke("prepare", mode, item=item), [str(protocol)])
            target = self.play / f"qrplay.dm_{protocol}"
            self.assertEqual(list(self.play.iterdir()), [target])
            self.assertEqual(target.read_bytes(), DEMO)
            self.assertEqual(target.stat().st_nlink, 1)
            target.unlink()

    def test_playback_lock_lifetime(self):
        for protocol in (68, 71):
            with self.subTest(protocol=protocol):
                item, = self.invoke("save", protocol=protocol)
                self.assertEqual(self.invoke("lock", item=item), [str(protocol)])
                self.assertEqual(list(self.play.iterdir()), [])
                self.assertEqual((self.store / f"{item}.dm_{protocol}").read_bytes(), DEMO)

    def test_save_requires_closed_writer(self):
        with self.source.open("r+b"):
            self.invoke("save", fault="DEMO_INVALID")
            self.assertEqual(self.invoke("list"), [])
        item, = self.invoke("save")
        self.assertEqual(self.invoke("list"), [item])

    def test_list_order_limit_and_unique_saves(self):
        ids = self.invoke("batch")
        self.assertEqual(len(set(ids)), 257)
        self.assertEqual(self.invoke("list"), sorted(ids, reverse=True)[:256])
        for item in ids:
            self.assertEqual((self.store / f"{item}.dm_71").read_bytes(), DEMO)

    def test_framing(self):
        for data in (b"", END, FIRST + END, FIRST + SECOND, DEMO[:-1], DEMO + b"x",
                     FIRST + SECOND + HEADER.pack(12, -1), FIRST + record(-2, b"x") + END,
                     FIRST + record(11, b"") + END, FIRST + record(11, bytes(16385)) + END,
                     FIRST + HEADER.pack(11, 100) + b"x" + END, HEADER.pack(1, -2) + SECOND + END):
            with self.subTest(length=len(data), prefix=data[:24]):
                self.source.write_bytes(data)
                self.invoke("save", fault="DEMO_INVALID")
        self.assertEqual(self.invoke("list"), [])
        # Cross both the 64 KiB framing window and the 256 KiB copy boundary.
        self.source.write_bytes(FIRST + b"".join(record(i, bytes(16384)) for i in range(11, 28)) + END)
        item, = self.invoke("save")
        self.assertEqual(self.invoke("prepare", item=item), ["71"])
        self.assertEqual((self.play / "qrplay.dm_71").read_bytes(), self.source.read_bytes())

    def test_invalid_inputs_and_compatibility(self):
        for mode in (0, 4):
            self.invoke("save", mode, fault="DEMO_INVALID")
            self.invoke("list", mode, fault="DEMO_INVALID")
        for key in (KEY.upper(), KEY[:-1], "g" * 64):
            self.invoke("save", key=key, fault="DEMO_INVALID")
        self.invoke("save", protocol=69, fault="DEMO_VERSION")
        item, = self.invoke("save")
        self.reject(item, key="a" * 64, fault="DEMO_VERSION")
        self.reject(item, key=KEY[:-1])
        self.reject(item, mode=4)
        for invalid in ("", item[:-1], item + "0", "../" + item, "x" + item[1:],
                        "20260229" + item[8:], "20260101240000" + item[14:],
                        item[:14] + "_" + item[15:], item[:-1] + "A", item + ".dm_71"):
            with self.subTest(item=invalid):
                self.assertEqual(self.invoke("valid", item=invalid), ["0"])
                self.reject(invalid)
        self.assertEqual(self.invoke("list"), [item])

    def test_foreign_files_and_receipt_binding(self):
        item, = self.invoke("save")
        receipt = (self.store / f"{item}.receipt").read_bytes()
        other = self.store.parent / "2"
        other.mkdir()
        (other / f"{item}.dm_71").write_bytes(DEMO)
        (other / f"{item}.receipt").write_bytes(receipt)
        self.reject(item, mode=2)
        self.assertEqual(self.invoke("list", 2), [])

        (self.store / "foreign.dm_71").write_bytes(DEMO)
        forged = item[:-1] + ("1" if item.endswith("0") else "0")
        (self.store / f"{forged}.dm_71").write_bytes(DEMO)
        self.reject(forged)
        (self.store / f"{forged}.receipt").write_bytes(receipt)
        self.reject(forged)
        self.assertEqual(self.invoke("list"), [item])
        for data in (b"foreign", receipt[:-1] + bytes([receipt[-1] ^ 1])):
            (self.store / f"{item}.receipt").write_bytes(data)
            self.reject(item)
            self.assertEqual(self.invoke("list"), [])

    def test_same_size_tampering_and_protocol_swap(self):
        item, = self.invoke("save")
        file = self.store / f"{item}.dm_71"
        file.write_bytes(DEMO.replace(b"packet", b"edited"))
        self.reject(item)
        file.write_bytes(DEMO)
        file.rename(file.with_suffix(".dm_68"))
        self.reject(item)

    def test_no_overwrite(self):
        item, = self.invoke("save")
        target = self.play / "qrplay.dm_71"
        target.write_bytes(b"keep")
        self.invoke("prepare", item=item, fault="DEMO_WRITE")
        self.assertEqual(list(self.play.iterdir()), [target])
        self.assertEqual(target.read_bytes(), b"keep")

    def test_hardlinks(self):
        link = self.root / "alias"
        link.hardlink_to(self.source)
        self.invoke("save", fault="DEMO_INVALID")
        link.unlink()
        item, = self.invoke("save")
        for suffix in (".dm_71", ".receipt"):
            link.hardlink_to(self.store / (item + suffix))
            self.reject(item)
            self.assertEqual(self.invoke("list"), [])
            link.unlink()
        self.assertEqual(self.invoke("list"), [item])

    def test_junction_in_store_path(self):
        import _winapi

        item, = self.invoke("save")
        original = self.root / "original"
        self.store.rename(original)
        _winapi.CreateJunction(str(original), str(self.store))
        try:
            self.reject(item)
            self.invoke("save", fault="DEMO_INVALID")
            self.invoke("list", fault="DEMO_INVALID")
            self.assertEqual(len(list(original.iterdir())), 2)
        finally:
            self.store.rmdir()

    def test_cancellation(self):
        item, = self.invoke("save")
        self.invoke("save", cancel=True, fault="CANCELLED")
        self.invoke("list", cancel=True, fault="CANCELLED")
        self.reject(item, cancel=True, fault="CANCELLED")
        self.assertEqual(self.invoke("list"), [item])
        self.assertEqual(self.invoke("prepare", item=item), ["71"])
