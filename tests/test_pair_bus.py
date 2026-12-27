# SPDX-License-Identifier: GPL-2.0-or-later
"""Use local Windows mappings between independent synthetic peers."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


SOURCE = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "pair_bus.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

static void check_lifecycle(const char *id) {
    char name[64];
    HANDLE owner, duplicate;
    QRPairEndpoint a = {NULL, 0}, b = {NULL, 0}, extra = {NULL, 0};
    assert(!qr_pair_name(NULL, name) && !qr_pair_name(id, NULL));
    assert(!qr_pair_create("bad", &owner) && !qr_pair_create("1234567890123456789012345678901/", &owner));
    assert(!qr_pair_create("AB123456789012345678901234567890", &owner));
    assert(!owner && !qr_pair_create(id, NULL));
    assert(!qr_pair_attach(id, 0, &extra) && qr_pair_state(NULL) < 0);
    QRPairBus *bus = qr_pair_create(id, &owner);
    assert(bus && owner && !qr_pair_create(id, &duplicate) && !duplicate);
    assert(!qr_pair_attach(id, 2, &extra));
    assert(qr_pair_state(bus) == 0);
    bus->bytes--;
    assert(!qr_pair_attach(id, 1, &extra));
    bus->bytes++;
    InterlockedExchange(&bus->version, 0);
    assert(!qr_pair_attach(id, 0, &extra));
    InterlockedExchange(&bus->version, QR_PAIR_MAGIC);
    assert(qr_pair_attach(id, 0, &a));
    assert(a.role == 0 && !qr_pair_attach(id, 0, &extra) && qr_pair_state(a.bus) == 0);
    assert(qr_pair_write(&a, "x", 1) == -1);
    assert(qr_pair_attach(id, 1, &b));
    assert(b.role == 1 && !qr_pair_attach(id, 1, &extra) && qr_pair_state(a.bus) == 1);
    char c = 'a';
    uint32_t length = 99;
    assert(qr_pair_write(&b, "b", 1) == 1);
    assert(qr_pair_read(&b, &c, 1, &length) == 0 && !length && c == 'a');
    assert(qr_pair_read(&a, &c, 1, &length) == 1 && length == 1 && c == 'b');
    InterlockedExchange(&bus->outbound[1].read_pos, -1);
    assert(qr_pair_read(&a, &c, 1, &length) == -1 && !length);
    assert(qr_pair_state(b.bus) == -1 && qr_pair_state(bus) == -1);
    assert(qr_pair_write(&b, &c, 1) == -1);
    qr_pair_leave(&a);
    qr_pair_leave(&b);
    qr_pair_destroy(bus, owner);
    assert(qr_pair_name(id, name));
    assert(!OpenFileMappingA(FILE_MAP_WRITE, FALSE, name));
    assert(GetLastError() == ERROR_FILE_NOT_FOUND);
    assert(!qr_pair_attach(id, 0, &extra));
}

static int peer(const char *id, unsigned role) {
    QRPairEndpoint endpoint = {NULL, 0};
    assert(qr_pair_attach(id, role, &endpoint));
    assert(!qr_pair_attach(id, 1 - role, &endpoint));
    QRPairBus *bus = endpoint.bus;
    ULONGLONG deadline = GetTickCount64() + 10000;
    while (qr_pair_state(bus) == 0 && GetTickCount64() < deadline) Sleep(1);
    assert(qr_pair_state(bus) == 1);
    unsigned char data[16384];
    for (unsigned i = 0; i < 128; ++i) {
        memset(data, (int)(role * 128 + i), sizeof(data));
        assert(qr_pair_write(&endpoint, data, sizeof(data)) == 1);
        uint32_t length = 0;
        int read;
        do {
            read = qr_pair_read(&endpoint, data, sizeof(data), &length);
            if (!read) Sleep(1);
        } while (!read && GetTickCount64() < deadline);
        assert(read == 1 && length == sizeof(data));
        for (unsigned j = 0; j < length; ++j) assert(data[j] == (1 - role) * 128 + i);
    }
    puts("copied");
    fflush(stdout);
    // Keep both endpoints alive until the supervisor has both results.
    assert(getchar() == 'q');
    qr_pair_leave(&endpoint);
    qr_pair_leave(&endpoint);
    return 0;
}

int main(int argc, char **argv) {
    assert(argc == 3);
    if (!strcmp(argv[1], "lifecycle")) {
        check_lifecycle(argv[2]);
    } else if (!strcmp(argv[1], "create")) {
        HANDLE owner;
        QRPairBus *bus = qr_pair_create(argv[2], &owner);
        assert(bus);
        puts("ready");
        fflush(stdout);
        int command = getchar();
        if (command == 's') {
            qr_pair_stop(bus);
            puts("stopped");
            fflush(stdout);
            command = getchar();
        }
        assert(command == 'q' && qr_pair_state(bus) == -1);
        qr_pair_destroy(bus, owner);
    } else if (!strcmp(argv[1], "early") || !strcmp(argv[1], "late")) {
        QRPairEndpoint client = {NULL, 0};
        assert(qr_pair_attach(argv[2], 1, &client));
        assert(qr_pair_state(client.bus) == (argv[1][0] == 'l'));
        // Exit without cooperative leave. The supervisor must notice.
        ExitProcess(13);
    } else if (!strcmp(argv[1], "survivor") || !strcmp(argv[1], "waiting")) {
        QRPairEndpoint host = {NULL, 0};
        assert(qr_pair_attach(argv[2], 0, &host));
        puts("attached");
        fflush(stdout);
        if (!strcmp(argv[1], "waiting")) {
            ULONGLONG deadline = GetTickCount64() + 10000;
            while (!qr_pair_state(host.bus) && GetTickCount64() < deadline) Sleep(1);
            assert(qr_pair_state(host.bus) == -1);
        } else {
            assert(getchar() == 's');
        }
        uint32_t length = 99;
        char data = 'a';
        assert(qr_pair_state(host.bus) == -1);
        assert(qr_pair_read(&host, &data, 1, &length) == -1 && !length && data == 'a');
        assert(qr_pair_write(&host, &data, 1) == -1);
        qr_pair_leave(&host);
    } else {
        return peer(argv[2], (unsigned)atoi(argv[1]));
    }
    return 0;
}
"""


@unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("gcc")
                     and shutil.which("g++"), "Needs the Windows lab and C and C++ compilers")
class PairBusTests(unittest.TestCase):
    def test_isolated_processes(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="pair-") as tmp:
            work = Path(tmp)
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            (work / "fixture.c").write_text(SOURCE, encoding="ascii", newline="\n")
            exe = work / "fixture.exe"
            subprocess.run(["gcc", "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-static",
                            "-I", include, "fixture.c", "-o", exe], cwd=work, env=env, check=True, timeout=90)
            visitor_exe = work / "visitor.exe"
            subprocess.run(["g++", "-x", "c++", "-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror",
                            "-static", "-I", include, "fixture.c", "-o", visitor_exe],
                           cwd=work, env=env, check=True, timeout=90)
            for binary in (exe, visitor_exe):
                subprocess.run([binary, "lifecycle", secrets.token_hex(16)], cwd=work, env=env,
                               check=True, timeout=15)
            session = secrets.token_hex(16)
            children = []

            def launch(role):
                binary = visitor_exe if role in ("1", "early", "late") else exe
                proc = subprocess.Popen([binary, role, session], cwd=work, env=env, text=True,
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE)
                children.append(proc)
                return proc

            reader = ThreadPoolExecutor(max_workers=1)

            def expect(proc, message):
                line = reader.submit(proc.stdout.readline).result(timeout=15)
                self.assertEqual(line.strip(), message)

            try:
                owner = launch("create")
                expect(owner, "ready")
                host, visitor = launch("0"), launch("1")
                for proc in (host, visitor):
                    expect(proc, "copied")
                for proc in (host, visitor, owner):
                    proc.communicate("q\n", timeout=10)
                    self.assertEqual(proc.returncode, 0)
                for moment in ("early", "late", "timeout"):
                    session = secrets.token_hex(16)
                    owner = launch("create")
                    expect(owner, "ready")
                    if moment != "early":
                        host = launch("waiting" if moment == "timeout" else "survivor")
                        expect(host, "attached")
                    if moment == "timeout":
                        # No visitor claims the second slot before the deadline.
                        with self.assertRaises(subprocess.TimeoutExpired):
                            host.wait(timeout=0.1)
                    else:
                        visitor = launch(moment)
                        self.assertEqual(visitor.wait(timeout=10), 13)
                    owner.stdin.write("s")
                    owner.stdin.flush()
                    expect(owner, "stopped")
                    if moment != "early":
                        host.communicate(None if moment == "timeout" else "s", timeout=10)
                        self.assertEqual(host.returncode, 0)
                    owner.communicate("q", timeout=10)
                    self.assertEqual(owner.returncode, 0)
            finally:
                for proc in reversed(children):
                    if proc.poll() is None:
                        proc.kill()
                    proc.wait(timeout=10)
                reader.shutdown(wait=True)
                for proc in children:
                    proc.stdin.close()
                    proc.stdout.close()
