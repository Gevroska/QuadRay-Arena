# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic peer member identities. Build and read fixtures only in the external lab."""
import hashlib
import os
from pathlib import Path
import random
import shutil
import struct
import subprocess
import tempfile
import unittest
import zipfile

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <bcrypt.h>
#include <atomic>
#include <cstdint>
#include <iostream>

// Count bytes at the real hash boundary and cancel deterministically during an update.
static std::atomic_bool cancelled{false};
static bool interrupt = false;
static std::uint64_t hashed = 0;
static ULONG largest = 0;

static NTSTATUS observe(BCRYPT_HASH_HANDLE hash, PUCHAR bytes, ULONG size, ULONG flags) {
    hashed += size;
    if (size > largest) largest = size;
    if (interrupt && hashed >= 65536) cancelled.store(true);
    return BCryptHashData(hash, bytes, size, flags);
}

#define BCryptHashData observe
#include "desktop_inputs.hpp"
#undef BCryptHashData
#include "peer_content.hpp"

int main(int argc, char **argv) {
    if (argc < 2) return 1;
    using namespace qr::input_detail;
    const std::string action = argv[1];
    if (action == "identity" && argc == 7) {
        using namespace qr::peer;
        const auto root = std::filesystem::current_path();
        const int mode = std::stoi(argv[2]);
        const char *pins[] = {"", argv[3], argv[3], argv[3]};
        try {
            const auto local = local_identity(root / "player", pins, root / "state", mode,
                std::stoi(argv[5]), argv[4], mode == 2 ? Path{} : root / "media", argv[6]);
            Lobby host;
            Packet offer, reply;
            if (host.open(7, local, offer) != Result::compatible ||
                respond(offer.data(), offer.size(), Kind::join, local, reply) != Result::compatible ||
                host.inspect(reply.data(), reply.size()) != Result::compatible) return 2;
            constexpr char digits[] = "0123456789abcdef";
            for (auto byte : offer) std::cout << digits[byte >> 4] << digits[byte & 15];
        } catch (const qr::Fault &error) {
            std::cout << error.what();
        }
        return 0;
    }
    pk3::MemberDigests digests;
    for (int i = 2; i < argc; ++i) digests.emplace_back(argv[i], "stale");
    pk3::Selection selection{action == "live"};
    pk3::Scripts scripts;
    pk3::Previews previews;
    qr::AppearanceCatalog looks;
    const Reader reader(checked_dir(std::filesystem::current_path()) / L"sample.pk3");
    interrupt = action == "interrupt";
    cancelled.store(action == "cancel");
    qr::cancel_flag = &cancelled;
    std::string status = "OK";
    try {
        pk3::validate(reader, selection, action == "scripts" ? &scripts : nullptr, false,
                      action == "previews" ? &previews : nullptr,
                      action == "looks" ? &looks : nullptr, &digests);
    } catch (const qr::Fault &error) {
        status = error.what();
    }
    qr::cancel_flag = nullptr;
    std::cout << status << '\n' << hashed << '\n' << largest << '\n';
    for (const auto &entry : digests)
        std::cout << entry.first << '\t' << entry.second << '\n';
}
"""

GAME = "vm/qagame.qvm"
CLIENT = "vm/cgame.qvm"
WORLD = "maps/test_2-west.bsp"
NAV = "maps/test_2-west.aas"
BLOCK = 65536


@unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                     "Needs Windows, an external lab and g++")
class PeerContentTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="peer-content-")
        cls.addClassCleanup(temp.cleanup)
        cls.work = Path(temp.name)
        cls.runner = cls.work / "check.exe"
        cls.package = cls.work / "sample.pk3"
        (cls.work / "check.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
        include = Path(__file__).resolve().parents[1] / "integration"
        env = dict(os.environ, TEMP=temp.name, TMP=temp.name, TMPDIR=temp.name)
        subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-O1",
                        "-I", include, "check.cpp", "-o", cls.runner, "-lbcrypt", "-lz"],
                       cwd=cls.work, env=env, check=True, timeout=120)

    def archive(self, members, method=zipfile.ZIP_STORED):
        with zipfile.ZipFile(self.package, "w") as archive:
            for name, body in members:
                info = zipfile.ZipInfo(name)
                # Restore literal separators after Windows ZipInfo normalization.
                info.filename = name
                archive.writestr(info, body, compress_type=method)

    def check(self, keys, bodies=None, *, action="read", fault=None):
        result = subprocess.run([self.runner, action, *keys], cwd=self.work, capture_output=True,
                                text=True, encoding="ascii", check=True, timeout=10)
        self.assertEqual(result.stderr, "")
        status, hashed, largest, *entries = result.stdout.splitlines()
        if fault:
            self.assertEqual(status, fault)
            self.assertEqual(entries, [key + "\t" for key in keys])
        else:
            self.assertEqual(status, "OK")
            self.assertEqual(entries, [key + "\t" + (hashlib.sha256(bodies[key]).hexdigest()
                                                    if key in bodies else "") for key in keys])
            self.assertEqual(int(hashed), sum(len(bodies[key]) for key in keys if key in bodies))
        self.assertLessEqual(int(largest), BLOCK)
        return int(hashed)

    def test_exact_bytes_and_request_order(self):
        bodies = {GAME: b"\0\xffgame\r\n", CLIENT: bytes(range(256)) * 256,
                  WORLD: random.Random(7).randbytes(2 * BLOCK + 17), NAV: b"n" * (BLOCK + 1)}
        members = [(r"MaPs\TEST_2-West.BsP", bodies[WORLD]), ("VM/QAGAME.qvm", bodies[GAME]),
                   ("other/" + CLIENT, b"nested"), (r"Vm\cGaMe.QVM", bodies[CLIENT]),
                   ("maps/test_2-WEST.AAS", bodies[NAV]), ("vm/ui.qvm", b"unrelated")]
        for method in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
            with self.subTest(method=method):
                self.archive(members, method)
                self.assertIn(rb"MaPs\TEST_2-West.BsP", self.package.read_bytes())
                self.check([NAV, GAME, CLIENT, WORLD], bodies)
                self.check([GAME], bodies)

    def test_absent_members_clear_stale_outputs(self):
        self.archive([(GAME, b"game"), ("other/" + WORLD, b"nested"), (CLIENT + ".bak", b"copy")])
        self.check([WORLD, GAME, CLIENT], {GAME: b"game"})
        self.check([WORLD, NAV], {})

    def test_invalid_requests(self):
        self.archive([(GAME, b"game")])
        for keys in ([], [GAME, GAME], [GAME, CLIENT, NAV, WORLD, "maps/second.bsp"]):
            with self.subTest(keys=keys):
                self.check(keys, fault="INPUT_LAYOUT")
        for key in ("", "vm/ui.qvm", "VM/cgame.qvm", r"vm\cgame.qvm", "maps/Campgrounds.bsp",
                    "maps/../test.bsp", "maps/a/b.aas", "maps/.bsp", "maps/a--b.bsp",
                    "maps/" + "a" * 49 + ".aas", "maps/test.cfg"):
            with self.subTest(key=key):
                self.check([GAME, key, NAV], fault="INPUT_LAYOUT")

    def test_incompatible_collectors(self):
        self.archive([(GAME, b"game")])
        for action in ("scripts", "previews", "looks"):
            with self.subTest(action=action):
                self.check([GAME], action=action, fault="INPUT_LAYOUT")

    def test_empty_and_ambiguous_selected_members(self):
        for entries in ([(WORLD, b"")], [(WORLD, b"map"), (r"MAPS\Test_2-West.BSP", b"map")]):
            with self.subTest(entries=entries):
                self.archive([(GAME, b"game"), *entries])
                self.check([GAME, WORLD], fault="INPUT_LAYOUT")

    def identity(self, mode, *, game=b"game", client=b"client", world=b"world", nav=b"nav",
                 cosmetic=b"ignored", method=zipfile.ZIP_STORED, rule=0, selection="", tamper=False, fault=None):
        def write(path, items):
            with zipfile.ZipFile(path, "w", compression=method) as archive:
                for key, body in items:
                    if body is not None:
                        archive.writestr(key, body)

        def lines(*parts):
            return ("\n".join(parts) + "\n").encode("ascii")

        def hexhash(data):
            return hashlib.sha256(data).hexdigest()

        profile = ("classic", "free", "live")[mode - 1]
        name = ("test_2-west", "relay", "campgrounds")[mode - 1]
        with tempfile.TemporaryDirectory(dir=self.work) as tmp:
            root = Path(tmp)
            (root / "state").mkdir()
            runtime = root / "player" / "runtime" / profile
            runtime.mkdir(parents=True)
            media = root / "media" / "baseq3"
            if mode != 2:
                media.mkdir(parents=True)
            files = ["ioquake3.exe", "renderer_opengl1.dll", "SDL2.dll"]
            for filename in files:
                (runtime / filename).write_bytes(filename.encode("ascii"))
            if mode == 3:
                world, nav = self.live_headers()
            maps = [(f"maps/{name}.bsp", world), (f"maps/{name}.aas", nav)]
            modules = [(GAME, game), (CLIENT, client)]
            extra = [("vm/ui.qvm", cosmetic), ("textures/swatch", cosmetic)]
            if mode == 1:
                for i in reversed(range(9)):
                    items = {0: [(GAME, b"old"), (WORLD, b"old")], 1: [maps[1]], 5: [modules[1], *extra],
                             8: [modules[0], maps[0]]}.get(i, extra)
                    write(media / f"pak{i}.pk3", items)
            else:
                files.append("support.pk3")
                write(runtime / files[-1], modules + extra + (maps if mode == 2 else []))
                if mode == 3:
                    write(media / "first.pk3", [maps[0], (GAME, b"decoy")])
                    write(media / "second.pk3", [maps[1], (CLIENT, b"decoy")])
            manifest = lines(f"QR_DESKTOP_1_{mode}", *(hexhash((runtime / f).read_bytes()) for f in files))
            (runtime / "build.txt").write_bytes(manifest)
            if tamper:
                (runtime / files[0]).write_bytes(b"modified")
            result = subprocess.run([self.runner, "identity", str(mode), hexhash(manifest), name, str(rule),
                                     selection], cwd=tmp, capture_output=True, check=True, timeout=10)
            self.assertEqual(result.stderr, b"")
            self.assertEqual(list((root / "state").iterdir()), [])
            if fault:
                self.assertEqual(result.stdout, fault.encode("ascii"))
                return
            self.assertEqual(len(result.stdout), 256, result.stdout)
            offer = bytes.fromhex(result.stdout.decode("ascii"))
            self.assertEqual(offer[6:12], struct.pack("<BBI", mode, rule, 71))
            self.assertEqual(offer[32:64], hashlib.sha256(b"ioquake3.exe").digest())
            self.assertEqual(offer[64:96], hashlib.sha256(lines("QR_MODULES_1", hexhash(game),
                                                                 hexhash(client))).digest())
            self.assertEqual(offer[96:], hashlib.sha256(lines("QR_ARENA_1", name, hexhash(world),
                                                               hexhash(nav))).digest())
            return offer

    def test_profile_precedence_and_repacking(self):
        for mode in (1, 2, 3):
            with self.subTest(mode=mode):
                offer = self.identity(mode)
                self.assertEqual(offer, self.identity(mode, cosmetic=b"new", method=zipfile.ZIP_DEFLATED))

    def test_independent_gameplay_and_arena_fields(self):
        before = self.identity(1, rule=4)
        after = self.identity(1, rule=4, client=b"update")
        self.assertNotEqual(before[64:96], after[64:96])
        self.assertEqual(before[96:], after[96:])
        after = self.identity(1, rule=4, nav=b"changed")
        self.assertEqual(before[64:96], after[64:96])
        self.assertNotEqual(before[96:], after[96:])

    def test_unsafe_incomplete_or_stale_content(self):
        self.identity(1, client=None, fault="LAN_MODULES")
        self.identity(2, world=None, fault="LAN_ARENA")
        self.identity(1, selection="stale", fault="INPUT_CHANGED")
        self.identity(3, tamper=True, fault="FILE_HASH")
        self.identity(1, rule=2, fault="LAN_INVALID")

    @staticmethod
    def live_headers():
        # Minimum disjoint records for the three required Live directory slots.
        world = bytearray(8 + 18 * 8)
        struct.pack_into("<4sI", world, 0, b"IBSP", 47)
        for slot, length in ((4, 48), (7, 40), (13, 104)):
            struct.pack_into("<II", world, 8 + slot * 8, len(world), length)
            world.extend(bytes(length))
        nav = struct.pack("<4sI", b"EAAS", 5) + bytes(1024)
        return world, nav

    def test_live_header_validation_still_applies(self):
        world, nav = self.live_headers()
        self.archive([(WORLD, world), (NAV, nav)])
        self.check([WORLD, NAV], {WORLD: world, NAV: nav}, action="live")
        for key, name, body in ((WORLD, "maps/Test_2-west.bsp", world),
                                (NAV, r"maps\test_2-west.aas", nav),
                                (WORLD, WORLD, b"x" * len(world)),
                                (NAV, NAV, nav[:1024]),
                                (NAV, NAV, b"x" * len(nav))):
            with self.subTest(name=name, length=len(body)):
                self.archive([(name, body)])
                self.check([key], action="live", fault="INPUT_LAYOUT")

    def test_late_crc_failure_discards_prior_result(self):
        body = b"unique stored bytes"
        self.archive([(GAME, b"game"), (WORLD, body)])
        damaged = bytearray(self.package.read_bytes())
        damaged[damaged.index(body)] ^= 1
        self.package.write_bytes(damaged)
        self.check([GAME, WORLD], fault="INPUT_LAYOUT")

    def test_cancellation_before_and_during_streaming(self):
        body = b"w" * (4 * BLOCK)
        self.archive([(GAME, b"game"), (WORLD, body)], zipfile.ZIP_DEFLATED)
        self.assertEqual(self.check([GAME, WORLD], action="cancel", fault="CANCELLED"), 0)
        hashed = self.check([GAME, WORLD], action="interrupt", fault="CANCELLED")
        self.assertGreaterEqual(hashed, BLOCK)
        self.assertLess(hashed, len(body))
