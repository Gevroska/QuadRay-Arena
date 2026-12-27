// SPDX-License-Identifier: GPL-2.0-or-later
// Local development only. Supervisor and two trusted Windows x64 processes.
// This is an IPC rendezvous, not authentication or a LAN listener.
#pragma once
#include "pair_packet.h"

#define QR_PAIR_MAGIC 0x51525001L
enum { QR_PAIR_HOST = 0, QR_PAIR_VISITOR = 1 };

typedef struct {
    volatile LONG version;
    uint32_t bytes;
    volatile LONG stopped;
    volatile LONG joined[2];
    QRPairQueue outbound[2];
} QRPairBus;
typedef char QRPairSize[(sizeof(QRPairBus) == 2097700u) ? 1 : -1];

// Never reopen an old session. The supervisor supplies a fresh random
// 128-bit identifier as 32 lowercase hexadecimal digits, never a path.
static inline int qr_pair_name(const char *id, char name[64]) {
    const char prefix[] = "Local\\QRArenaPair1-";
    if (!id || !name || strlen(id) != 32) return 0;
    for (unsigned i = 0; i < 32; ++i) {
        char c = id[i];
        if ((c < '0' || c > '9') && (c < 'a' || c > 'f')) return 0;
    }
    memcpy(name, prefix, sizeof(prefix) - 1);
    memcpy(name + sizeof(prefix) - 1, id, 33);
    return 1;
}

// The supervisor keeps this zero-initialized mapping through both child
// exits. It is the only creator and must reject an existing object.
// Keep the kernel handle as well as the view. A view alone does not
// preserve the mapping name for a child that attaches later.
static inline QRPairBus *qr_pair_create(const char *id, HANDLE *owner) {
    char name[64];
    if (!owner) return NULL;
    *owner = NULL;
    if (!qr_pair_name(id, name)) return NULL;
    HANDLE handle = CreateFileMappingA(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE,
                                       0, sizeof(QRPairBus), name);
    if (!handle) return NULL;
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        CloseHandle(handle);
        return NULL;
    }
    QRPairBus *bus = (QRPairBus *)MapViewOfFile(handle, FILE_MAP_WRITE, 0, 0, sizeof(QRPairBus));
    if (!bus) {
        CloseHandle(handle);
        return NULL;
    }
    *owner = handle;
    bus->bytes = sizeof(QRPairBus);
    InterlockedExchange(&bus->version, QR_PAIR_MAGIC);
    return bus;
}

// Any participant may stop the entire pair. No session is reusable. The
// supervisor also stops on a child exit, readiness deadline or lost peer.
static inline void qr_pair_stop(QRPairBus *bus) {
    if (bus) InterlockedExchange(&bus->stopped, 1);
}

// Each process releases its view once, on its own thread after final use.
static inline void qr_pair_detach(QRPairBus *bus) {
    if (!bus) return;
    qr_pair_stop(bus);
    UnmapViewOfFile(bus);
}

// Supervisor only. Release the matching owner handle after both exits.
static inline void qr_pair_destroy(QRPairBus *bus, HANDLE owner) {
    qr_pair_detach(bus);
    if (owner) CloseHandle(owner);
}

// -1 closed or incompatible, 0 waiting, 1 both transport endpoints ready.
// The server separately decides when both players are active in the match.
static inline int qr_pair_state(QRPairBus *bus) {
    if (!bus || InterlockedCompareExchange(&bus->version, 0, 0) != QR_PAIR_MAGIC ||
        bus->bytes != sizeof(QRPairBus) || InterlockedCompareExchange(&bus->stopped, 0, 0)) return -1;
    LONG host = InterlockedCompareExchange(&bus->joined[0], 0, 0);
    LONG visitor = InterlockedCompareExchange(&bus->joined[1], 0, 0);
    if ((unsigned)host > 1 || (unsigned)visitor > 1) return -1;
    if (InterlockedCompareExchange(&bus->stopped, 0, 0)) return -1;
    return host && visitor;
}

// Process-local, zero-initialized, noncopyable by contract. Keep the
// claimed role fixed from a successful attach until leave on the owner
// thread. Pointers and handles never appear in the shared layout.
typedef struct {
    QRPairBus *bus;
    unsigned role;
} QRPairEndpoint;

// A duplicate claim must not revoke an endpoint or stop the other side.
static inline int qr_pair_attach(const char *id, unsigned role, QRPairEndpoint *peer) {
    char name[64];
    if (!peer || peer->bus || role > 1 || !qr_pair_name(id, name)) return 0;
    HANDLE handle = OpenFileMappingA(FILE_MAP_WRITE, FALSE, name);
    if (!handle) return 0;
    QRPairBus *bus = (QRPairBus *)MapViewOfFile(handle, FILE_MAP_WRITE, 0, 0, sizeof(QRPairBus));
    CloseHandle(handle);
    if (!bus) return 0;
    if (qr_pair_state(bus) < 0 || InterlockedCompareExchange(&bus->joined[role], 1, 0) != 0 ||
        qr_pair_state(bus) < 0) {
        UnmapViewOfFile(bus);
        return 0;
    }
    peer->bus = bus;
    peer->role = role;
    return 1;
}

static inline void qr_pair_leave(QRPairEndpoint *peer) {
    if (!peer) return;
    qr_pair_detach(peer->bus);
    peer->bus = NULL;
    peer->role = 0;
}

// Owner thread only. No waiting, clock reads, retries or implicit loopback.
// A full queue drops the newest datagram. Invalid transfers stop both sides.
// A copy already admitted may finish while another process requests stop.
static inline int qr_pair_write(QRPairEndpoint *peer, const void *data, uint32_t length) {
    if (!peer || peer->role > 1 || qr_pair_state(peer->bus) != 1) return -1;
    int result = qr_pair_send(&peer->bus->outbound[peer->role], data, length);
    if (result < 0) qr_pair_stop(peer->bus);
    return result;
}

static inline int qr_pair_read(QRPairEndpoint *peer, void *data, uint32_t capacity, uint32_t *length) {
    if (length) *length = 0;
    if (!peer || peer->role > 1 || qr_pair_state(peer->bus) != 1) return -1;
    int result = qr_pair_receive(&peer->bus->outbound[1 - peer->role], data, capacity, length);
    if (result < 0) qr_pair_stop(peer->bus);
    return result;
}
