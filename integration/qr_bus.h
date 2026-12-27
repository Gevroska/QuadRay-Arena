// SPDX-License-Identifier: GPL-2.0-or-later
// QuadRay Arena shared-memory transport for Windows x64.
// Windows x64 only, exchange CPU pixels, never pointers or engine structures.
#pragma once
#define WIN32_LEAN_AND_MEAN
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <string.h>
#include <windows.h>
#include <stdint.h>
#include <stdlib.h>
#define QR_W 960
#define QR_H 540
#define QR_BYTES (QR_W*QR_H*4)
#define QR_MAGIC 0x51520001
typedef struct {
    volatile LONG state; // 0 empty, 1 producer, 2 ready, 3 reader
    uint32_t number;
    unsigned char rgba[QR_BYTES];
} QRSlot;
typedef struct {
    uint32_t magic;
    volatile LONG shutdown, produced, skipped, displayed, active, width, height;
    QRSlot slots[2];
} QRBus;
static QRBus *qr_connect(void) {
    const char *name = getenv("QR_SESSION");
    if (!name || strncmp(name, "Local\\QRArena", 13) || strlen(name)!=45) return NULL;
    HANDLE h = OpenFileMappingA(FILE_MAP_ALL_ACCESS, FALSE, name);
    if (!h) return NULL;
    QRBus *bus = (QRBus *)MapViewOfFile(h, FILE_MAP_ALL_ACCESS, 0, 0, sizeof(QRBus));
    CloseHandle(h);
    if (bus && bus->magic!=QR_MAGIC) { UnmapViewOfFile(bus); return NULL; }
    return bus;
}
