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

int main(int argc, char **argv) {
    using Catalog = qr::AppearanceCatalog;
    namespace pk3 = qr::input_detail::pk3;
    if (!Catalog::valid("a_b-9/z") || !Catalog::valid(std::string(46, 'x') + "/-") ||
        Catalog::valid(std::string(47, 'x') + "/z") || Catalog::valid(std::string("a/b\0", 4))) return 3;
    for (auto bad : {"", "/", "a", "a/", "/b", "A/b", "a/B", "a\\b", "a/b/c",
                     "a/..", "a/b;c", "a/b c", "a/b\n", "a/\xff"})
        if (Catalog::valid(bad)) return 4;
    try {
        Catalog scan;
        pk3::Selection selection{false};
        const auto root = std::filesystem::current_path();
        for (int i = 1; i < argc; ++i) {
            qr::input_detail::Reader reader(root / argv[i]);
            pk3::validate(reader, selection, nullptr, false, nullptr, &scan);
        }
        scan.finish();
        const auto result = std::move(scan);
        if (result.portrait(result.choices.size())) return 5;
        for (size_t i = 0; i < result.choices.size(); ++i) {
            std::cout << result.choices[i];
            if (const auto *bytes = result.portrait(i)) {
                const auto *data = reinterpret_cast<const Bytef *>(bytes->data());
                std::cout << ' ' << bytes->size() << ' ' << crc32(0, data, static_cast<uInt>(bytes->size()));
            }
            std::cout << '\n';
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

    def scan(self, *packages, corrupt=False):
        command = [self.runner]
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
