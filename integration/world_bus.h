// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <stdint.h>
#include <string.h>

// One optional named section per native session. Header + fixed
// material and static UV tables + triangles*120 bytes are copied into a Godot value.
// All fields are little-endian. No names, paths, pointers or file handles.
#define QR_WORLD_VERSION 0x51525702u
// Material use v1. Only a plain opaque static image can carry a selector.
// The low 13 bits still name the shared color. Legacy readers reject tagged IDs.
#define QR_WORLD_USE_V1 0xa000u
#define QR_WORLD_IMAGE_MASK 0x1fffu
#define QR_DRAW_USE_V1 0x51550000u
// Static v2 only. Low word 3 with positive surface light identifies
// a separately composited glow. Exact flags 3 still denote sky.
#define QR_WORLD_COMPOSITED 2u
// Static v2 extension. Bit 15 with a cover selects paired rotation v1.
// Alone it selects a transformed base.
// Older readers reject the previously reserved bit. Actor v3 assigns
// bits 14 and 15 independently to visibility in its compact table.
#define QR_WORLD_BASE_UV 0x8000u
// Static v2 only. The exact low word below and a positive high word
// denote a nonblocking additive area source with no UV transform.
#define QR_WORLD_LIGHT_ONLY 0x8003u
// Static v2 planar reflector. Exact word, no image, cutoff or roughness.
#define QR_WORLD_MIRROR 2u
#define QR_ACTOR_VERSION 0x51525703u
// Actor v3 only. Exact low bits 0..2 combined, plus optional visibility.
// An identity-colored opaque image is unlit at the primary hit only.
#define QR_ACTOR_UNLIT 0x0007u
#define QR_ACTOR_INDIRECT 0x4000u
#define QR_ACTOR_NO_SHADOW 0x8000u
#define QR_WORLD_TRIANGLES 1048576u
#define QR_WORLD_MATERIALS 8192u
#define QR_ACTOR_PREFIX (32u + QR_WORLD_MATERIALS * 16u)
#define QR_WORLD_PREFIX (QR_ACTOR_PREFIX + QR_WORLD_MATERIALS * 32u)
#define QR_WORLD_BYTES (QR_WORLD_PREFIX + QR_WORLD_TRIANGLES * 120u)
typedef struct {
    float xyz[3], uv[2];
    uint32_t material, tint;
    float normal[3];
} QRWorldVertex;
typedef struct {
    // Flags: bit 0 approximate, bit 1 special static class, bits 2..14 static
    // source-alpha cover texture (zero for none), bits 16..31 surface light.
    uint32_t texture, flags;
    // Inverse cutout v1 on static v2 and actor v3 reserves exactly -0.5
    // for alpha < 0.5. Zero disables testing, positive values mean >=.
    float cutoff, roughness;
} QRWorldMaterial;
// Static base UVs with or without a cover. All zero disables the transform.
// Apply scroll, turbulence and scale in order at each vertex. The offset
// is subtracted from the engine's frame time in seconds.
// For paired rotation v1 the same eight floats store the two rotation
// speeds (degrees/s), shared sine base and amplitude, two rates (Hz),
// common phase (cycles) and time offset (seconds), in that order.
typedef struct {
    float scroll[2], scale[2], amplitude, phase, frequency, offset;
} QRWorldUV;
typedef struct {
    volatile int32_t state; // 0 empty, 1 writing, 2 ready, 3 reading, 4 copied, -1 rejected
    uint32_t version, generation, triangles, materials, surfaces, omitted, approximate;
    QRWorldMaterial table[QR_WORLD_MATERIALS];
    QRWorldUV uv[QR_WORLD_MATERIALS];
    QRWorldVertex vertices[3 * QR_WORLD_TRIANGLES];
} QRWorld;
typedef char QRWorldSizeCheck[sizeof(QRWorld)==QR_WORLD_BYTES ? 1 : -1];

#if defined(_WIN32) && defined(QR_WORLD_TRANSPORT)
// The desktop engine accepts only the explicit per-match opt-in from its
// launcher. Standalone extraction fixtures have no desktop control bus.
static inline int qr_world_enabled(void) {
    if (getenv("QR_DESKTOP")) {
#ifdef QR_DESKTOP_CONTROLS
        return qr_desktop_world_enabled();
#else
        return 0;
#endif
    }
    const char *opt = getenv("QR_TRACE_WORLD");
    return opt && !strcmp(opt, "1");
}
// Keep the creator handle open until shutdown. A view alone cannot
// keep the section name available for a subsequently launched engine.
// The desktop host supplies its own random session, never its environment.
static inline QRWorld *qr_world_section(const char *session, HANDLE *owner_handle) {
    const int create = owner_handle != NULL;
    char name[64];
    if (!session || strlen(session) != 45 ||
        strncmp(session, "Local\\QRArena", 13) ||
        strspn(session + 13, "0123456789abcdefABCDEF") != 32) return NULL;
    memcpy(name, session, 45);
    memcpy(name + 45, "-world-v2", sizeof("-world-v2"));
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
static inline QRWorld *qr_world_map(HANDLE *owner_handle) {
    if (!qr_world_enabled() || (owner_handle && getenv("QR_DESKTOP"))) return NULL;
    return qr_world_section(getenv("QR_SESSION"), owner_handle);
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
