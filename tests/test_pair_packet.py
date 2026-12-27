# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic Windows packet queue checks for both native callers."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


SOURCE = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "pair_packet.h"
#include <stdio.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "Packet check failed at line %d: %s\n", __LINE__, #expr); \
        ExitProcess(1); \
    } \
} while (0)

enum { LIMIT = 16384, COUNT = 16384 };
// Static storage keeps the ring off the thread stacks for its entire lifetime.
static QRPairQueue ring;
static unsigned char output[LIMIT + 1];
static uint32_t length;

static void failed_send(QRPairQueue *q, const void *data, uint32_t size, int expected) {
    const LONG read = ring.read_pos, write = ring.write_pos;
    CHECK(qr_pair_send(q, data, size) == expected);
    CHECK(ring.read_pos == read && ring.write_pos == write);
}

static void failed_receive(QRPairQueue *q, void *data, uint32_t capacity,
                           uint32_t *size, int expected) {
    const LONG read = ring.read_pos, write = ring.write_pos;
    memset(output, 0xa5, sizeof output);
    length = UINT32_MAX;
    CHECK(qr_pair_receive(q, data, capacity, size) == expected);
    CHECK(!size || *size == 0);
    CHECK(ring.read_pos == read && ring.write_pos == write);
    for (size_t i = 0; i < sizeof output; ++i) CHECK(output[i] == 0xa5);
}

static void boundaries(void) {
    unsigned char input[LIMIT + 1];
    for (size_t i = 0; i < sizeof input; ++i) input[i] = (unsigned char)i;
    failed_receive(&ring, output, LIMIT, &length, 0);
    failed_send(NULL, input, 1, -1);
    failed_send(&ring, NULL, 1, -1);
    failed_send(&ring, input, 0, -1);
    failed_send(&ring, input, LIMIT + 1, -1);
    failed_send(&ring, input, UINT32_MAX, -1);

    CHECK(qr_pair_send(&ring, input, LIMIT) == 1);
    memset(input, 0xcc, sizeof input);
    failed_receive(NULL, output, LIMIT, &length, -1);
    failed_receive(&ring, NULL, LIMIT, &length, -1);
    failed_receive(&ring, output, LIMIT, NULL, -1);
    failed_receive(&ring, output, 0, &length, -1);
    failed_receive(&ring, output, LIMIT - 1, &length, -1);
    CHECK(qr_pair_receive(&ring, output, LIMIT, &length) == 1);
    CHECK(length == LIMIT && output[LIMIT] == 0xa5);
    for (size_t i = 0; i < LIMIT; ++i) CHECK(output[i] == (unsigned char)i);

    CHECK(qr_pair_send(&ring, input, 1) == 1);
    CHECK(qr_pair_receive(&ring, output, 1, &length) == 1);
    CHECK(length == 1 && output[0] == 0xcc && output[1] == 1);
}

static void wrap_and_drop(void) {
    // Shift the full and empty boundaries by one slot per round.
    for (uint32_t base = 0; base < 64 * 63; base += 63) {
        const LONG start = ring.read_pos;
        for (uint32_t i = base; i < base + 63; ++i) {
            CHECK(qr_pair_send(&ring, &i, sizeof i) == 1);
        }
        CHECK(ring.read_pos == start && ring.write_pos == (start + 63) % 64);
        const uint32_t dropped = UINT32_MAX;
        failed_send(&ring, &dropped, sizeof dropped, 0);
        for (uint32_t i = base; i < base + 63; ++i) {
            uint32_t received = 0;
            CHECK(qr_pair_receive(&ring, &received, sizeof received, &length) == 1);
            CHECK(length == sizeof received && received == i);
        }
        CHECK(ring.read_pos == (start + 63) % 64 && ring.write_pos == ring.read_pos);
        failed_receive(&ring, output, LIMIT, &length, 0);
    }
}

static void malformed(void) {
    const LONG indices[] = {-1, 64, 65};
    const uint32_t sizes[] = {0, LIMIT + 1, UINT32_MAX};
    for (size_t i = 0; i < sizeof indices / sizeof indices[0]; ++i) {
        for (int bad_read = 0; bad_read <= 1; ++bad_read) {
            ring.read_pos = bad_read ? indices[i] : 0;
            ring.write_pos = bad_read ? 1 : indices[i];
            failed_send(&ring, output, 1, -1);
            failed_receive(&ring, output, LIMIT, &length, -1);
        }
    }
    ring.read_pos = 63;
    ring.write_pos = 0;
    for (size_t i = 0; i < sizeof sizes / sizeof sizes[0]; ++i) {
        ring.slots[63].length = sizes[i];
        failed_receive(&ring, output, sizeof output, &length, -1);
    }
}

static uint32_t packet_size(uint32_t sequence) {
    if (sequence % 127 == 0) return LIMIT;
    return 4 + sequence % 1021;
}

static DWORD WINAPI producer(void *unused) {
    (void)unused;
    unsigned char bytes[LIMIT];
    for (uint32_t seq = 0; seq < COUNT; ++seq) {
        const uint32_t size = packet_size(seq);
        memcpy(bytes, &seq, sizeof seq);
        for (uint32_t i = sizeof seq; i < size; ++i) bytes[i] = (unsigned char)(seq + 31*i);
        int result;
        while ((result = qr_pair_send(&ring, bytes, size)) == 0) SwitchToThread();
        CHECK(result == 1);
    }
    return 0;
}

static DWORD WINAPI consumer(void *unused) {
    (void)unused;
    for (uint32_t expected = 0; expected < COUNT; ++expected) {
        int result;
        while ((result = qr_pair_receive(&ring, output, LIMIT, &length)) == 0) {
            CHECK(length == 0);
            SwitchToThread();
        }
        CHECK(result == 1 && length == packet_size(expected));
        CHECK(memcmp(output, &expected, sizeof expected) == 0);
        for (uint32_t i = sizeof expected; i < length; ++i) {
            CHECK(output[i] == (unsigned char)(expected + 31*i));
        }
    }
    return 0;
}

int main(void) {
    boundaries();
    wrap_and_drop();
    malformed();
    memset(&ring, 0, sizeof ring);
    // Only the two workers touch the queue until both have exited.
    HANDLE threads[2];
    threads[0] = CreateThread(NULL, 0, producer, NULL, 0, NULL);
    threads[1] = CreateThread(NULL, 0, consumer, NULL, 0, NULL);
    CHECK(threads[0] && threads[1]);
    CHECK(WaitForMultipleObjects(2, threads, TRUE, 10000) == WAIT_OBJECT_0);
    for (int i = 0; i < 2; ++i) {
        DWORD status;
        CHECK(GetExitCodeThread(threads[i], &status) && status == 0);
        CHECK(CloseHandle(threads[i]));
    }
    CHECK(ring.read_pos == 0 && ring.write_pos == 0);
    failed_receive(&ring, output, LIMIT, &length, 0);
    return 0;
}
"""


@unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB"),
                     "Needs Windows and an external lab")
class PairPacketTests(unittest.TestCase):
    def run_harness(self, compiler: str, standard: str, source: str) -> None:
        tool = shutil.which(compiler)
        if not tool:
            self.skipTest(f"Needs {compiler}")
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="pair-") as tmp:
            work = Path(tmp)
            (work / source).write_text(SOURCE, encoding="utf-8", newline="\n")
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            subprocess.run([tool, "-std=" + standard, "-Wall", "-Wextra", "-Werror", "-O2",
                            "-static", "-I", include, source, "-o", "check.exe"],
                           cwd=work, env=env, check=True, timeout=60)
            subprocess.run([work / "check.exe"], cwd=work, env=env, check=True, timeout=20)

    def test_c11(self) -> None:
        self.run_harness("gcc", "c11", "check.c")

    def test_cpp17(self) -> None:
        self.run_harness("g++", "c++17", "check.cpp")
