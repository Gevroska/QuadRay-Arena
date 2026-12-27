# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the setup parser with synthetic requests in the external lab."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "preferences.hpp"
#include <cstdio>
#include <iostream>
#include <iterator>
#include <locale>
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#endif

struct Comma : std::numpunct<char> {
    char do_decimal_point() const override { return ','; }
};

int main() {
#ifdef _WIN32
    // Test the actual bytes, including CR, Ctrl-Z and the output line endings.
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
#endif
    std::locale::global(std::locale(std::locale::classic(), new Comma));
    const std::string input{std::istreambuf_iterator<char>(std::cin), std::istreambuf_iterator<char>()};
    try {
        std::cout << qr::preference_config(input);
    } catch (const std::invalid_argument &error) {
        std::cout << error.what();
        return 2;
    }
}
"""

DEFAULT = "30 0 90 225 1 1 0 1 24 0 1 0 18"
CONFIG = """set sensitivity 3.0
set m_pitch 0.022
set cg_fov 90
set cg_zoomFov 22.5
set cg_autoswitch 1
set cg_drawGun 1
set cg_simpleItems 0
set cg_crosshairSize 24
set cg_marks 1
set cg_drawFPS 0
set s_volume 0.18
"""


def changed(index, value):
    fields = DEFAULT.split()
    fields[index] = str(value)
    return " ".join(fields)


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                     "Needs g++ and an external lab")
class PreferenceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        lab = prep.external("QUADRAY_LAB")
        temp = tempfile.TemporaryDirectory(dir=lab, prefix="preferences-")
        cls.addClassCleanup(temp.cleanup)
        cls.work = Path(temp.name)
        cls.runner = cls.work / "preferences.exe"
        (cls.work / "fixture.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
        include = Path(__file__).resolve().parents[1] / "integration"
        env = dict(os.environ, TEMP=temp.name, TMP=temp.name, TMPDIR=temp.name)
        subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", include,
                        "fixture.cpp", "-o", cls.runner], cwd=cls.work, env=env, check=True, timeout=90)

    def check_request(self, request, expected=None):
        with self.subTest(request=request):
            result = subprocess.run([self.runner], cwd=self.work, input=request.encode("utf-8"),
                                    capture_output=True, timeout=10)
            self.assertEqual(result.stderr, b"")
            self.assertEqual((result.returncode, result.stdout),
                             (2, b"SETUP_INVALID") if expected is None else (0, expected.encode("ascii")))

    def test_exact_defaults_and_message_limit(self):
        self.check_request(DEFAULT, CONFIG)
        padded = DEFAULT.rjust(128, "0")
        self.check_request(padded, CONFIG)
        self.check_request("0" + padded)

    def test_independent_controls_and_limits(self):
        for index, value, old, new in [
            (0, 1, "sensitivity 3.0", "sensitivity 0.1"),
            (0, 300, "sensitivity 3.0", "sensitivity 30.0"),
            (1, 1, "m_pitch 0.022", "m_pitch -0.022"),
            (2, 75, "cg_fov 90", "cg_fov 75"),
            (2, 130, "cg_fov 90", "cg_fov 130"),
            (3, 100, "cg_zoomFov 22.5", "cg_zoomFov 10.0"),
            (3, 750, "cg_zoomFov 22.5", "cg_zoomFov 75.0"),
            (4, 0, "cg_autoswitch 1", "cg_autoswitch 0"),
            (5, 0, "cg_drawGun 1", "cg_drawGun 0"),
            (6, 1, "cg_simpleItems 0", "cg_simpleItems 1"),
            (7, 0, "set cg_crosshairSize", "set cg_drawCrosshair 0\nset cg_crosshairSize"),
            (8, 8, "cg_crosshairSize 24", "cg_crosshairSize 8"),
            (8, 64, "cg_crosshairSize 24", "cg_crosshairSize 64"),
            (9, 1, "set cg_marks", "set cg_bobpitch 0\nset cg_bobroll 0\nset cg_marks"),
            (10, 0, "cg_marks 1", "cg_marks 0"),
            (11, 1, "cg_drawFPS 0", "cg_drawFPS 1"),
            (12, 0, "s_volume 0.18", "s_volume 0.00"),
            (12, 7, "s_volume 0.18", "s_volume 0.07"),
            (12, 100, "s_volume 0.18", "s_volume 1.00"),
        ]:
            self.check_request(changed(index, value), CONFIG.replace(old, new))

    def test_out_of_range(self):
        for index, value in enumerate([301, 2, 131, 751, 2, 2, 2, 2, 65, 2, 2, 2, 101]):
            self.check_request(changed(index, value))
        for index, value in [(0, 0), (2, 74), (3, 99), (8, 7)]:
            self.check_request(changed(index, value))

    def test_unsigned_ascii_only(self):
        for bad in ["-0", "+0", "0.", "0x0", "0e1", "\u0660", "4294967296", "9" * 80]:
            self.check_request(changed(1, bad))

    def test_framing_and_command_injection(self):
        for bad in ["", "SETUP " + DEFAULT, " " + DEFAULT, DEFAULT + " ", DEFAULT + " 0",
                    DEFAULT.rsplit(" ", 1)[0], changed(12, ""), DEFAULT + "\n", DEFAULT + "\0",
                    DEFAULT + "\x1a", DEFAULT + ";quit", DEFAULT + "\nset g_speed 500",
                    changed(3, '225";quit'), changed(6, "0\0;quit")]:
            self.check_request(bad)
        for separator in ["  ", "\t", "\r", "\n", "\0", ","]:
            self.check_request(DEFAULT.replace(" ", separator, 1))
