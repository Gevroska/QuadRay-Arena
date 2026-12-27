// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

// Renderer thread only. Snapshot the submitted main view before any world
// or model draw can replace its entities, lighting coordinates or clock.
// The extra bytes belong to the same frame slot as the camera.
typedef struct {
    uint32_t version, generation, time_ms, skipped;
    float near_plane, far_plane;
    uint32_t count, additive, bytes, omitted, approximate, failed;
} QRActorHeader;
typedef struct { float xyz[3], radius, rgb[3]; uint32_t reserved; } QRPoint;
typedef char QRActorSizes[sizeof(QRActorHeader) == 48 && sizeof(QRPoint) == 32 ? 1 : -1];
static QRActorHeader qr_frame;
#include "world_lamps.h"
static QRPoint qr_points[32];
// Render owner only. Cache copied point values for one loaded map, never
// pointers into the engine or the mutable entity parser cursor.
#define QR_LAMP_CAP 4064u
static QRPoint qr_lamps[QR_LAMP_CAP + 1u]; // One optional v4 sun follows all map points.
static unsigned qr_lamp_epoch;
static int qr_lamp_count;
static unsigned qr_frame_lamps;
static QRWorld *qr_actors;

// A respawning item can start at exactly zero scale. All its vertices
// coincide at the finite origin, so there is no triangle to intersect.
// An attached hook can also supply just a forward axis. Its transformed
// triangles are collinear. Retain all other singular-transform checks.
static int qr_collapsed_mesh(const refEntity_t *entity) {
    int forward = 0;
    for (int i = 0; i < 3; ++i) {
        if (!qr_world_finite(entity->origin[i])) return 0;
        for (int j = 0; j < 3; ++j) {
            uint32_t bits;
            memcpy(&bits, &entity->axis[i][j], sizeof(bits));
            if (!(bits & 0x7fffffffu)) continue;
            if (i != 0 || !qr_world_finite(entity->axis[i][j])) return 0;
            forward = 1;
        }
    }
    return forward ? (entity->renderfx & RF_NOSHADOW) != 0 : entity->nonNormalizedAxes != 0;
}

static int qr_collect_actors(QRWorld *out, const trRefdef_t *view) {
    QRWorldLookup lookup = {0};
    if (view->num_entities < 0 || view->num_entities > MAX_REFENTITIES ||
        (view->num_entities && !view->entities)) return 0;
    for (int i = 0; i < view->num_entities; ++i) {
        const refEntity_t *entity = &view->entities[i].e;
        int handle = entity->hModel;
        if (entity->reType != RT_MODEL || handle <= 0 || handle >= tr.numModels ||
            handle >= MAX_MOD_KNOWN || !tr.models[handle] ||
            (entity->renderfx & (RF_FIRST_PERSON | RF_DEPTHHACK))) {
            ++qr_frame.skipped;
            continue;
        }
        lookup.actor_flags = entity->renderfx & RF_THIRD_PERSON ? QR_ACTOR_INDIRECT : 0u;
        const model_t *model = tr.models[handle];
        if (model->type == MOD_MESH) {
            // Solid brush movers suppress legacy stencil shadows too, but
            // must still block light when a door closes.
            if (entity->renderfx & RF_NOSHADOW) lookup.actor_flags |= QR_ACTOR_NO_SHADOW;
            if (qr_collapsed_mesh(entity)) {
                ++qr_frame.skipped;
                continue;
            }
            if (!qr_world_md3(out, &lookup, model, entity, ids)) return 0;
        } else if (model->type == MOD_BRUSH && tr.world && model->bmodel != tr.world->bmodels) {
            qr_scene_issue = QR_SCENE_BRUSH;
            const bmodel_t *brush = model->bmodel;
            if (!brush || !tr.world->surfaces || brush->numSurfaces < 0 ||
                brush->numSurfaces > tr.world->numsurfaces) return 0;
            uintptr_t delta = (uintptr_t)brush->firstSurface - (uintptr_t)tr.world->surfaces;
            size_t stride = sizeof(msurface_t);
            unsigned start = out->triangles * 3;
            if (delta % stride || delta / stride > (unsigned)(tr.world->numsurfaces - brush->numSurfaces))
                return 0;
            // Collision-only movers have a valid empty range, sometimes
            // starting one past the last surface. There is nothing to trace.
            if (!brush->numSurfaces) {
                ++qr_frame.skipped;
                continue;
            }
            if (!qr_world_brush(out, &lookup, brush, ids)) return 0;
            for (unsigned j = start; j < out->triangles * 3; ++j)
                if (!qr_actor_transform(&out->vertices[j], entity)) return 0;
        } else {
            ++qr_frame.skipped;
        }
    }
    return 1;
}

// A dynamic light is an approximation. Use a point emitter with intensity
// proportional to squared range. Retain the original additive flag mask.
static int qr_collect_lights(const trRefdef_t *view) {
    if (view->num_dlights < 0 || view->num_dlights > 32 ||
        (view->num_dlights && !view->dlights)) return 0;
    for (int i = 0; i < view->num_dlights; ++i) {
        const dlight_t *light = view->dlights + i;
        float range = light->radius;
        if (!qr_world_finite(range) || range < 0 || range > 131072) return 0;
        QRPoint *point = &qr_points[i];
        for (int j = 0; j < 3; ++j) {
            if (!qr_world_finite(light->origin[j]) || !qr_world_finite(light->color[j]) ||
                light->color[j] < 0) return 0;
            point->xyz[j] = light->origin[j];
            point->rgb[j] = light->color[j] * range * range * 0.25f;
            if (!qr_world_finite(point->rgb[j])) return 0;
        }
        point->radius = 0;
        point->reserved = 0;
        if (light->additive) qr_frame.additive |= 1u << i;
    }
    qr_frame.count = (unsigned)view->num_dlights;
    return 1;
}

// Borrow the registered world on the renderer thread. A global default sun
// or a directive from a different registered shader is not a map source.
static void qr_append_sun(const world_t *world) {
    if (!world || !world->bmodels || !world->surfaces ||
        qr_lamp_count < 0 || (unsigned)qr_lamp_count > QR_LAMP_CAP) return;
    const bmodel_t *model = world->bmodels;
    if (!model->firstSurface || model->numSurfaces < 1 || model->numSurfaces > world->numsurfaces) return;
    uintptr_t offset = (uintptr_t)model->firstSurface - (uintptr_t)world->surfaces;
    size_t stride = sizeof(msurface_t);
    if (offset % stride || offset / stride > (unsigned)(world->numsurfaces - model->numSurfaces)) return;
    QRPoint sun = {{0, 0, 0}, 0, {0, 0, 0}, 1};
    if (qr_world_sun(model, sun.xyz, sun.rgb)) qr_lamps[qr_lamp_count++] = sun;
}

static int qr_continuous;
static QRWorld *qr_stream_world;
void QR_EndCapture(void) {
    if (qr_stream_world) UnmapViewOfFile(qr_stream_world);
    qr_stream_world = NULL;
    qr_lamp_epoch = 0;
    qr_lamp_count = 0;
    qr_frame_lamps = 0;
    if (qr_actors) VirtualFree(qr_actors, 0, MEM_RELEASE);
    qr_actors = NULL;
    memset(&qr_frame, 0, sizeof(qr_frame));
}

static void qr_discard_frame(void) {
    if (!qr_continuous) QR_EndCapture();
    else memset(&qr_frame, 0, sizeof(qr_frame));
}

void QR_CaptureActors(float near_plane, float far_plane) {
    static int enabled = -1;
    static LONG copied;
    if (enabled < 0) {
        const char *stream = getenv("QR_PATH_VIEW");
        enabled = qr_world_enabled();
        qr_continuous = enabled && stream && !strcmp(stream, "1");
    }
    if (!enabled) return;
    qr_discard_frame();
    qr_frame_lamps = 0;
    if (!connect_native() || !shared->connected) return;
    LONG epoch = shared->epoch;
    if (epoch <= 0 || epoch == copied) return;
    if (!qr_stream_world) qr_stream_world = qr_world_map(NULL);
    if (!qr_stream_world) return;
    LONG state = InterlockedCompareExchange(qr_world_state(qr_stream_world), 0, 0);
    if (qr_stream_world->generation == (unsigned)epoch &&
        (state == -1 || (state == 4 && !qr_continuous))) {
        copied = epoch;
        QR_EndCapture();
        return;
    }
    qr_frame.version = 0x51524601u;
    qr_frame.generation = (unsigned)epoch;
    qr_frame.time_ms = (unsigned)backEnd.refdef.time;
    qr_frame.near_plane = near_plane;
    qr_frame.far_plane = far_plane;
    qr_frame.failed = 1;
    qr_scene_issue = QR_SCENE_LIGHT;
    if (!qr_collect_lights(&backEnd.refdef)) return;
    if (qr_continuous && tr.world) {
        if (qr_lamp_epoch != (unsigned)epoch) {
            qr_lamp_count = qr_map_lamps(tr.world->entityString, qr_lamps, QR_LAMP_CAP);
            qr_append_sun(tr.world);
            qr_lamp_epoch = (unsigned)epoch;
        }
        qr_scene_issue = QR_SCENE_MAP;
        if (qr_lamp_count < 0) return;
        qr_frame_lamps = (unsigned)qr_lamp_count;
    }
    if (qr_actors) memset(qr_actors, 0, QR_ACTOR_PREFIX);
    else qr_actors = (QRWorld *)VirtualAlloc(NULL, QR_WORLD_BYTES, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    qr_scene_issue = QR_SCENE_MEMORY;
    if (!qr_actors) return;
    qr_scene_issue = QR_SCENE_ACTOR;
    if (!qr_collect_actors(qr_actors, &backEnd.refdef)) return;
    qr_actors->state = 3;
    qr_actors->version = QR_ACTOR_VERSION;
    qr_actors->generation = (unsigned)epoch;
    qr_frame.omitted = qr_actors->omitted;
    qr_frame.approximate = qr_actors->approximate;
    if (qr_actors->triangles) qr_frame.bytes = QR_ACTOR_PREFIX + qr_actors->triangles * 120u;
    qr_frame.failed = 0;
}

// A rejected or oversized diagnostic must never truncate the raster frame.
static unsigned qr_frame_size(unsigned available) {
    if (!qr_frame.version || qr_frame.generation != (unsigned)shared->epoch ||
        available < sizeof(qr_frame)) return 0;
    unsigned size = sizeof(qr_frame) + (qr_frame.count + qr_frame_lamps) * sizeof(QRPoint) + qr_frame.bytes;
    if (qr_frame.failed || size > available) {
        if (!qr_frame.failed) qr_scene_issue = QR_SCENE_CAPACITY;
        qr_frame.failed = 1;
        qr_frame.count = qr_frame.bytes = qr_frame_lamps = 0;
        return sizeof(qr_frame);
    }
    return size;
}

static void qr_write_frame(unsigned char *dst) {
    QRActorHeader header = qr_frame;
    if (qr_continuous) {
        // Actor packet v2 replaces the v1 error word on the wire only.
        // A missing or mismatched stamp must never reuse camera history.
        header.version = 0x51524602u;
        // The rejected v2 header carries no actor payload. Keep the existing
        // rejection bit exact and tag the otherwise unused omission count.
        if (qr_frame.failed) header.omitted = 0x51520000u | (unsigned)qr_scene_issue;
        // v3 retains the dynamic additive mask and the v2 camera word.
        // The high half of the count gives the trailing static lights.
        if (qr_frame_lamps) {
            // In v4 only, the final static record is a typed directional sun.
            header.version = qr_lamps[qr_frame_lamps - 1].reserved == 1 ? 0x51524604u : 0x51524603u;
            header.count |= qr_frame_lamps << 16;
        }
        LONG64 stamp = qr_view_stamp ? InterlockedCompareExchange64(qr_view_stamp, 0, 0) : 0;
        header.failed = qr_frame.failed ? 0x80000000u :
            ((unsigned)stamp == qr_frame.time_ms ? (unsigned)((uint64_t)stamp >> 32) : 0);
    }
    memcpy(dst, &header, sizeof(header));
    dst += sizeof(qr_frame);
    unsigned light_bytes = qr_frame.count * sizeof(QRPoint);
    memcpy(dst, qr_points, light_bytes);
    dst += light_bytes;
    unsigned map_bytes = qr_frame_lamps * sizeof(QRPoint);
    if (map_bytes) memcpy(dst, qr_lamps, map_bytes);
    if (qr_frame.bytes) {
        // Keep the per-frame actor payload compact. Only the static
        // map copy includes the parallel UV transform table.
        dst += map_bytes;
        memcpy(dst, qr_actors, QR_ACTOR_PREFIX);
        memcpy(dst + QR_ACTOR_PREFIX, qr_actors->vertices, qr_frame.bytes - QR_ACTOR_PREFIX);
    }
}
