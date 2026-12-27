// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <stdint.h>
#include <string.h>

// One optional named section per native developer session. Header + fixed
// material table + exactly triangles*120 bytes are copied into a Godot value.
// All fields are little-endian. No names, paths, pointers or file handles.
#define QR_WORLD_VERSION 0x51525701u
#define QR_WORLD_TRIANGLES 1048576u
#define QR_WORLD_MATERIALS 8192u
#define QR_WORLD_PREFIX (32u + QR_WORLD_MATERIALS * 16u)
#define QR_WORLD_BYTES (QR_WORLD_PREFIX + QR_WORLD_TRIANGLES * 120u)
typedef struct {
    float xyz[3], uv[2];
    uint32_t material, tint;
    float normal[3];
} QRWorldVertex;
typedef struct {
    uint32_t texture, flags; // bit 0 approximate, bits 16..31 surface light
    float cutoff, roughness;
} QRWorldMaterial;
typedef struct {
    volatile int32_t state; // 0 empty, 1 writing, 2 ready, 3 reading, 4 copied, -1 rejected
    uint32_t version, generation, triangles, materials, surfaces, omitted, approximate;
    QRWorldMaterial table[QR_WORLD_MATERIALS];
    QRWorldVertex vertices[3 * QR_WORLD_TRIANGLES];
} QRWorld;
typedef char QRWorldSizeCheck[sizeof(QRWorld)==QR_WORLD_BYTES ? 1 : -1];

#if defined(_WIN32) && defined(QR_WORLD_TRANSPORT)
// Include after the native transport. Refuse inherited opt-ins on desktop.
// Keep the creator handle open until shutdown. A view alone cannot
// keep the section name available for a subsequently launched engine.
static inline int qr_world_enabled(void) {
    const char *opt = getenv("QR_TRACE_WORLD");
    return opt && !strcmp(opt, "1") && !getenv("QR_DESKTOP");
}
static inline QRWorld *qr_world_map(HANDLE *owner_handle) {
    const int create = owner_handle != NULL;
    char name[64];
    const char *session = getenv("QR_SESSION");
    if (!qr_world_enabled() || !session || strlen(session) != 45 ||
        strncmp(session, "Local\\QRArena", 13) ||
        strspn(session + 13, "0123456789abcdefABCDEF") != 32) return NULL;
    memcpy(name, session, 45);
    memcpy(name + 45, "-world-v1", sizeof("-world-v1"));
    HANDLE mapping = create ? CreateFileMappingA(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE,
                                            0, QR_WORLD_BYTES, name)
                      : OpenFileMappingA(FILE_MAP_ALL_ACCESS, FALSE, name);
    if (!mapping) return NULL;
    QRWorld *view = NULL;
    if (!create || GetLastError() != ERROR_ALREADY_EXISTS)
        view = (QRWorld *)MapViewOfFile(mapping, FILE_MAP_ALL_ACCESS, 0, 0, QR_WORLD_BYTES);
    if (view && create) *owner_handle = mapping;
    else CloseHandle(mapping);
    return view;
}
static inline volatile LONG *qr_world_state(QRWorld *world) {
    return (volatile LONG *)&world->state;
}
// Called by the sole reader after acknowledging a copied generation.
// A producer can supersede it with state 1, but only this reader can set 4.
static inline int qr_world_retire(QRWorld *world, uint32_t generation) {
    return world && generation && world->generation == generation &&
        InterlockedCompareExchange(qr_world_state(world), -1, 4) == 4;
}
#endif
