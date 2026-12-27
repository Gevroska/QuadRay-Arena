// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef QUADRAY_PAIR_PACKET_H
#define QUADRAY_PAIR_PACKET_H

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <stdint.h>
#include <string.h>

enum { QR_PAIR_PACKET_BYTES = 16384, QR_PAIR_SLOTS = 64 };

typedef struct QRPairPacket {
    uint32_t length;
    unsigned char data[QR_PAIR_PACKET_BYTES];
} QRPairPacket;

// Windows x64, one queue per direction. The owner zeroes naturally aligned
// shared memory before use and stops both peers before reset or unmapping.
// Only the producer writes write_pos and only the consumer writes read_pos.
// One slot stays free to distinguish a full queue from an empty one.
typedef struct QRPairQueue {
    volatile LONG read_pos, write_pos;
    QRPairPacket slots[QR_PAIR_SLOTS];
} QRPairQueue;

// Callers own the buffers for the duration of each call. Keep data, length
// and queue storage disjoint. Both calls return 1 for a copy or -1 on error.
// Close the pair on invalid state. No failed call advances either cursor.
static inline int qr_pair_send(QRPairQueue *queue, const void *data, uint32_t length) {
    if (!queue || !data || !length || length > QR_PAIR_PACKET_BYTES) return -1;

    const LONG write = InterlockedCompareExchange(&queue->write_pos, 0, 0);
    const LONG read = InterlockedCompareExchange(&queue->read_pos, 0, 0);
    if (write < 0 || write >= QR_PAIR_SLOTS || read < 0 || read >= QR_PAIR_SLOTS) return -1;
    const LONG next = (write + 1) % QR_PAIR_SLOTS;
    if (next == read) return 0;  // Full, drop the new packet.

    QRPairPacket *slot = &queue->slots[write];
    slot->length = length;
    memcpy(slot->data, data, length);
    InterlockedExchange(&queue->write_pos, next);  // Publish the completed copy.
    return 1;
}

// A short destination leaves the packet queued. Only a successful receive
// changes the destination bytes. All sizes are in bytes.
static inline int qr_pair_receive(QRPairQueue *queue, void *data, uint32_t capacity, uint32_t *length) {
    if (!length) return -1;
    *length = 0;
    if (!queue || !data || !capacity) return -1;

    const LONG read = InterlockedCompareExchange(&queue->read_pos, 0, 0);
    const LONG write = InterlockedCompareExchange(&queue->write_pos, 0, 0);
    if (read < 0 || read >= QR_PAIR_SLOTS || write < 0 || write >= QR_PAIR_SLOTS) return -1;
    if (read == write) return 0;  // Empty.

    const QRPairPacket *slot = &queue->slots[read];
    const uint32_t size = slot->length;
    if (!size || size > QR_PAIR_PACKET_BYTES || size > capacity) return -1;
    memcpy(data, slot->data, size);
    *length = size;
    InterlockedExchange(&queue->read_pos, (read + 1) % QR_PAIR_SLOTS);  // Release for reuse.
    return 1;
}

#endif
