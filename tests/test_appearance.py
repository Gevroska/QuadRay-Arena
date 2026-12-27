# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the Classic catalog through synthetic PK3 files in the external lab."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
import zlib

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "desktop_inputs.hpp"
#include <iostream>

using Catalog = qr::AppearanceCatalog;

// Probe declared lengths without generating huge archives or inflating junk.
int capture_limits() {
    const std::string root = "models/players/unit/";
    Catalog scan;
    for (auto file : {"lower.md3", "animation.cfg", "head_one.skin", "body.tga"})
        if (scan.include(root + file, 1)) return 10;
    scan = Catalog(true);
    for (auto file : {"face.png", "extra.md3", "extra.cfg", "lower_.skin", "other_one.skin",
                      "icon.jpg", "a.b.tga", "sub/file.jpg", "../bad.tga", "x\nx.jpg", ".jpg"})
        if (scan.include(root + file, 1)) return 11;
    constexpr size_t mib = 1024 * 1024;
    if (!scan.include(root + "lower.md3", 8 * mib) ||
        !scan.include(root + "face.jpg", 2 * mib) ||
        !scan.include(root + "animation.cfg", 65536) ||
        !scan.include(root + "head_one.skin", 65536)) return 12;
    scan = Catalog(true);
    for (int i = 0; i < 20; ++i)
        if (!scan.include("models/players/m" + std::to_string(i) + "/lower.md3", 8 * mib)) return 13;
    if (scan.include(root + "head.md3", 1) || !scan.include(root + "icon_one.jpg", 1)) return 14;
    scan = Catalog(true);
    for (int i = 0; i < 8192; ++i)
        if (!scan.include(root + std::to_string(i) + ".jpg", 1)) return 15;
    if (scan.include(root + "extra.jpg", 1) || !scan.include(root + "icon_one.tga", 1)) return 16;
    scan = {};
    return scan.include(root + "reset.jpg", 1) ? 17 : 0;
}

void describe(const std::string &bytes) {
    const auto *data = reinterpret_cast<const Bytef *>(bytes.data());
    std::cout << ' ' << bytes.size() << ' ' << crc32(0, data, static_cast<uInt>(bytes.size()));
}

int main(int argc, char **argv) {
    namespace pk3 = qr::input_detail::pk3;
    if (!Catalog::valid("a_b-9/z") || !Catalog::valid(std::string(46, 'x') + "/-") ||
        Catalog::valid(std::string(47, 'x') + "/z") || Catalog::valid(std::string("a/b\0", 4))) return 3;
    for (auto bad : {"", "/", "a", "a/", "/b", "A/b", "a/B", "a\\b", "a/b/c",
                     "a/..", "a/b;c", "a/b c", "a/b\n", "a/\xff"})
        if (Catalog::valid(bad)) return 4;
    try {
        if (argc == 2 && std::string_view(argv[1]) == "--limits") return capture_limits();
        const bool pose = argc > 1 && std::string_view(argv[1]) == "--pose";
        Catalog scan(pose);
        pk3::Selection selection{false};
        const auto root = std::filesystem::current_path();
        for (int i = pose ? 2 : 1; i < argc; ++i) {
            qr::input_detail::Reader reader(root / argv[i]);
            pk3::validate(reader, selection, nullptr, false, nullptr, &scan);
        }
        if (scan.pose(0, 0)) return 6;
        scan.finish();
        const auto result = std::move(scan);
        if (result.portrait(result.choices.size()) || result.pose(result.choices.size(), 0) ||
            result.pose(0, 136) || result.pose(0, size_t(-1))) return 5;
        for (size_t i = 0; i < result.choices.size(); ++i) {
            std::cout << result.choices[i];
            if (const auto *bytes = result.portrait(i)) describe(*bytes);
            std::cout << '\n';
            for (size_t part = 0; part < 136; ++part) {
                const auto *bytes = result.pose(i, part);
                if (!bytes) continue;
                if (!pose || bytes->empty() || bytes != result.pose(i, part)) return 7;
                std::cout << part;
                describe(*bytes);
                std::cout << '\n';
            }
        }
    } catch (const qr::Fault &error) {
        std::cout << error.what();
        return 2;
    }
}
"""


def files(model, *skins):
    root = f"models/players/{model}/"
    parts = ("lower", "upper", "head")
    names = ["animation.cfg", *(part + ".md3" for part in parts)]
    names.extend(f"{part}_{skin}.skin" for skin in skins for part in parts)
    return [(root + name, b"x") for name in names]


def icon(model, skin, data, extension="tga"):
    return f"models/players/{model}/icon_{skin}.{extension}", data


def row(key, data):
    return f"{key} {len(data)} {zlib.crc32(data)}"


def parts(*data):
    return [row(i, value) for i, value in enumerate(data) if value is not None]


@unittest.skipUnless(sys.platform == "win32" and os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                     "Needs the external Windows integration toolchain")
class AppearanceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        lab = prep.external("QUADRAY_LAB")
        temp = tempfile.TemporaryDirectory(dir=lab, prefix="appearance-")
        cls.addClassCleanup(temp.cleanup)
        cls.work = Path(temp.name)
        cls.runner = cls.work / "appearance.exe"
        (cls.work / "fixture.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
        include = Path(__file__).resolve().parents[1] / "integration"
        env = dict(os.environ, TEMP=temp.name, TMP=temp.name, TMPDIR=temp.name)
        subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", include,
                        "fixture.cpp", "-lbcrypt", "-lz", "-o", cls.runner],
                       cwd=cls.work, env=env, check=True, timeout=90)

    def scan(self, *packages, corrupt=False, pose=False):
        command = [self.runner]
        if pose:
            command.append("--pose")
        for index, entries in enumerate(packages):
            file = self.work / f"fixture{index}.pk3"
            command.append(file.name)
            method = zipfile.ZIP_DEFLATED if index % 2 else zipfile.ZIP_STORED
            with zipfile.ZipFile(file, "w", compression=method) as archive:
                for name, data in entries:
                    archive.writestr(name, data)
            if corrupt:
                content = file.read_bytes()
                self.assertEqual(content.count(b"portrait-data"), 1)
                file.write_bytes(content.replace(b"portrait-data", b"portrait-fail"))
        result = subprocess.run(command, cwd=self.work, text=True, capture_output=True, timeout=15)
        self.assertEqual(result.stderr, "")
        self.assertEqual(result.returncode, 2 if corrupt else 0, result.stdout)
        return result.stdout.splitlines()

    def test_unrelated_arena_text_is_not_a_model_descriptor(self):
        entries = files("probe", "base") + [("scripts/x.arena", b"x" * 8192)]
        self.assertEqual(self.scan(entries), ["probe/base"])

    def test_complete_sets_and_virtual_names(self):
        entries = files("Zed", "Sea_2", "Ice-7") + files("a", "b") + files("a-1", "c")
        for index in range(7):
            missing = files(f"partial{index}", "one")
            del missing[index]
            entries.extend(missing)
        for bad in ["../bad", "one/two", "bad.name", "a b", "a;quit", "x" * 47, ""]:
            entries.extend(files(bad, "b") + files("b" + str(len(entries)), bad))
        entries.extend(files("x" * 46, "a"))
        entries.extend(files("mixed", "a")[:-1] + files("mixed", "b")[-1:])
        self.assertEqual(self.scan(entries), ["a-1/c", "a/b", "x" * 46 + "/a", "zed/ice-7", "zed/sea_2"])

    def test_mount_precedence_duplicates_and_binary_portraits(self):
        base = files("One", "base", "other") + files("Two", "red") + files("Three", "blue")
        base += files("Four", "bright") + files("Five", "cool") + files("Six", "dark")
        base += [icon("One", "base", b"old"), icon("One", "other", b"binary\0\xff", "jpg"),
                 icon("Four", "bright", b"hidden"), icon("Five", "cool", b"hidden"),
                 icon("Six", "dark", b"hidden")]
        high = [(r"MODELS\PLAYERS\ONE\ICON_BASE.TGA", b"new\0"), icon("one", "base", b"other", "jpg"),
                ("models/players/two/head.md3", b""),
                ("models/players/three/head_blue.skin", b"one"),
                ("MODELS/PLAYERS/THREE/HEAD_BLUE.SKIN", b"two"),
                icon("four", "bright", b"first"), icon("FOUR", "BRIGHT", b"alias"),
                icon("five", "cool", b"x" * (512 * 1024 + 1)), icon("six", "dark", b"")]
        high += files("Split", "new")[:3]
        base += files("split", "NEW")[3:] + [icon("ONE", "BASE", b"lower alias")]
        self.assertEqual(self.scan(high, base),
                         ["five/cool", "four/bright", row("one/base", b"new\0"),
                          row("one/other", b"binary\0\xff"), "six/dark", "split/new"])

    def test_sorted_choice_limit_and_icon_budget(self):
        skins = [f"s{i:03}" for i in range(260)]
        entries = files("unit", *reversed(skins))
        data = b"x" * (512 * 1024)
        entries.extend(icon("unit", name, data) for name in skins[:16])
        entries.append(icon("unit", skins[16], b"x"))
        expected = [row("unit/" + name, data) for name in skins[:16]]
        expected.extend("unit/" + name for name in skins[16:256])
        self.assertEqual(self.scan(entries), expected)

    def test_record_limit_still_checks_retained_members(self):
        entries = files("unit", "ok", "ambiguous")
        entries.extend((f"models/players/filler{i}/head.md3", b"x") for i in range(4093))
        entries.append(("MODELS/PLAYERS/UNIT/HEAD_AMBIGUOUS.SKIN", b"duplicate"))
        entries.extend(files("extra", "one"))
        self.assertEqual(self.scan(entries, files("unit", "ambiguous")), ["unit/ok"])

    def test_portrait_requires_verified_bytes(self):
        entries = files("unit", "test") + [icon("unit", "test", b"portrait-data")]
        self.assertEqual(self.scan(entries, corrupt=True), ["INPUT_LAYOUT"])

    def test_pose_capture_limits_and_default_reset(self):
        subprocess.run([self.runner, "--limits"], cwd=self.work, check=True, timeout=15)

    def test_pose_uses_shared_body_matching_skins_and_verified_local_textures(self):
        root = "models/players/unit/"
        entries = [(name, bytes([i])) for i, (name, _) in enumerate(files("unit", "red", "blue"))]
        entries.extend([(root + "z.TGA", b"z"), (root + "a-1.jpg", b"old"),
                        (root + "icon.tga", b"icon"), (root + "icon_unused.jpg", b"unused"),
                        (root + "sub/path.jpg", b"bad"), (root + "a\nb.tga", b"bad"),
                        (root + "a.b.tga", b"bad"), (root + "a b.jpg", b"bad"),
                        (root + "a.jpg.png", b"bad"), (root + "../escape.jpg", b"bad"),
                        (root + "lower_other.skin", b"other"), icon("unit", "red", b"portrait")])
        entries.extend(files("unit2", "one") + [("models/players/unit2/z.tga", b"other")])
        high = [(r"MODELS\PLAYERS\UNIT\A-1.JPG", b"\0\xff"), (root + "A_2.TGA", b"stripe"),
                (root + "UPPER.MD3", b"new"), (root + "head_RED.skin", b"patched")]
        body = [b"\x01", b"new", b"\x03", b"\0"]
        textures = [b"a-1.jpg\na_2.tga\nz.tga", b"\0\xff", b"stripe", b"z"]
        expected = ["unit/blue", *parts(*body, b"\x07", b"\x08", b"\x09", *textures),
                    row("unit/red", b"portrait"), *parts(*body, b"\x04", b"\x05", b"patched", *textures),
                    "unit2/one", *parts(*([b"x"] * 7), b"z.tga", b"other")]
        self.assertEqual(self.scan(high, entries, pose=True), expected)
        self.assertEqual(self.scan(high, entries), ["unit/blue", row("unit/red", b"portrait"), "unit2/one"])

    def test_pose_tombstones_and_same_package_duplicates_hide_lower_files(self):
        root = "models/players/unit/"
        high = [(root + "lower.md3", b"x" * (8 * 1024 * 1024 + 1)),
                (root + "animation.cfg", b"x" * 65537), (root + "upper_one.skin", b"x" * 65537),
                (root + "ambiguous.jpg", b"first"), (root + "AMBIGUOUS.JPG", b"second"),
                (root + "zero.jpg", b""), (root + "huge.tga", b"x" * (2 * 1024 * 1024 + 1)),
                (root + "keep.jpg", b"first"), (root + "head_two.skin", b"first"),
                (root + "HEAD_TWO.SKIN", b"second"), ("models/players/bad/upper.md3", b"")]
        base = files("unit", "one", "two") + files("bad", "one")
        base.extend((root + file, b"old") for file in
                    ["ambiguous.jpg", "zero.jpg", "huge.tga", "keep.jpg", "KEEP.JPG"])
        expected = parts(None, b"x", b"x", None, b"x", None, b"x", b"keep.jpg", b"first")
        self.assertEqual(self.scan(high, base, pose=True), ["unit/one", *expected])
        self.assertEqual(self.scan(high, base), ["unit/one"])

    def test_texture_table_sorted_and_capped_after_shadowing(self):
        root = "models/players/unit/"
        names = [f"t{i:03}.jpg" for i in range(130)]
        entries = files("unit", "one") + [(root + name, name.encode()) for name in reversed(names)]
        kept = names[1:129]
        expected = parts(*([b"x"] * 7), "\n".join(kept).encode(), *(name.encode() for name in kept))
        entries.append((root + names[0].upper(), b"alias"))
        self.assertEqual(self.scan(entries, pose=True), ["unit/one", *expected])

    def test_paint_aliases_are_local_bounded_and_shadowed(self):
        script = b"""
        // A shared image may supply two distinct materials.
        "MODELS/PLAYERS/UNIT/paint" { { map textures/sfx/glow } { clampMap models/players/UNIT/base.TGA } }
        models/players/unit/matte { { map textures/sfx/glow } }
        models/players/unit/tint { { map textures/sfx/glow.tga } }
        models/players/unit/escape { { map textures/sfx/../glow } }
        models/players/unit/swapped { { map models/players/other/base.tga } }
        models/players/unit/fake { { videoMap textures/sfx/glow } }
        /* models/players/unit/comment { { map textures/sfx/glow } } */
        """
        lower = files("unit", "test") + [
            ("models/players/unit/base.jpg", b"body"), ("textures/sfx/glow.jpg", b"shared"),
            ("models/players/other/base.tga", b"wrong"), ("scripts/player.shader", script)]
        table = b"base.jpg\n*matte\n*paint\n*tint"
        expected = ["unit/test", *parts(*([b"x"] * 7), table, b"body", b"shared", b"body", b"shared")]
        self.assertEqual(self.scan(lower, pose=True), expected)
        self.assertEqual(self.scan(lower), ["unit/test"])
        direct = ["unit/test", *parts(*([b"x"] * 7), b"base.jpg", b"body")]
        for top in [[("SCRIPTS/player.shader", b"")], [("scripts/second.shader", script)],
                    [("scripts/player.shader", b"x" * (512 * 1024 + 1))],
                    [("scripts/player.shader", script), ("SCRIPTS/player.shader", script)]]:
            self.assertEqual(self.scan(top + [("extra", b"x")], lower, pose=True), direct)
        shadow = ["unit/test", *parts(*([b"x"] * 7), b"base.jpg\n*paint", b"body", b"body")]
        self.assertEqual(self.scan([("textures/sfx/glow.jpg", b""), ("extra", b"x")], lower, pose=True), shadow)

    def test_hidden_surfaces_do_not_expose_a_texture(self):
        script = b"models/players/unit/mask { surfaceparm nodraw }"
        entries = files("unit", "test") + [("scripts/preview.shader", script)]
        table = parts(*([b"x"] * 7), b"!mask")
        self.assertEqual(self.scan(entries, pose=True), ["unit/test", *table])
        entries.append(("scripts/duplicate.shader", script))
        self.assertEqual(self.scan(entries, pose=True), ["unit/test", *parts(*([b"x"] * 7))])

    def test_pose_requires_verified_bytes(self):
        entries = files("unit", "one") + [("models/players/unit/body.jpg", b"portrait-data")]
        self.assertEqual(self.scan(entries, corrupt=True, pose=True), ["INPUT_LAYOUT"])
