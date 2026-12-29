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
static int qr_has_spots; // Valid only for qr_lamp_epoch on the renderer thread.
static unsigned qr_frame_lamps;
static QRWorld *qr_actors;

// Optional v5/v6 tail, renderer thread only. Offsets count actor triangles
// in this frame, including untracked models. No engine handles cross the bus.
typedef struct {
    uint32_t magic, serial, snapshot, count;
    uint32_t ranges[255][3];
} QRBrushRanges;
typedef char QRBrushSize[sizeof(QRBrushRanges) == 16 + 255 * 12 ? 1 : -1];
static QRBrushRanges qr_ranges;
static unsigned qr_range_bytes; // Reserved by qr_frame_size for this write only.

static void qr_clear_ranges(void) {
    memset(&qr_ranges, 0, sizeof(qr_ranges));
    qr_range_bytes = 0;
}

static const model_t *qr_submitted_model(const refEntity_t *entity) {
    int handle = entity->hModel;
    if (entity->reType != RT_MODEL || handle <= 0 || handle >= tr.numModels ||
        handle >= MAX_MOD_KNOWN) return NULL;
    return tr.models[handle];
}

// Validate membership before dereferencing the submitted brush. The world
// model is zero and only 1..255 have a corresponding snapshot mask bit.
static int qr_inline_index(const bmodel_t *brush) {
    if (!brush || !tr.world->bmodels || tr.world->numBModels <= 0 ||
        tr.world->numBModels > MAX_MAP_MODELS) return -1;
    uintptr_t base = (uintptr_t)tr.world->bmodels, address = (uintptr_t)brush;
    if (address < base) return -1;
    uintptr_t delta = address - base;
    if (delta % sizeof(*brush) || delta / sizeof(*brush) >= (unsigned)tr.world->numBModels)
        return -1;
    return (int)(delta / sizeof(*brush));
}

// Only right-handed rigid motion supplies history. Keep scaled, hidden
// and deformed geometry in the regular actor packet as before.
static int qr_rigid_brush(const refEntity_t *entity, const bmodel_t *brush) {
    if (entity->nonNormalizedAxes || (entity->renderfx & (RF_THIRD_PERSON | RF_CROSSHAIR))) return 0;
    for (int i = 0; i < 3; ++i) {
        const float *a = entity->axis[i], *b = entity->axis[(i + 1) % 3];
        const float *c = entity->axis[(i + 2) % 3];
        double squared = 0;
        if (!qr_world_finite(entity->origin[i]) || fabsf(entity->origin[i]) > 131072) return 0;
        for (int j = 0; j < 3; ++j) {
            int k = (j + 1) % 3, l = (j + 2) % 3;
            if (!qr_world_finite(a[j]) || fabs((double)a[k] * b[l] - (double)a[l] * b[k] - c[j]) > 0.0001)
                return 0;
            squared += (double)a[j] * a[j];
        }
        if (fabs(squared - 1.0) > 0.0001) return 0;
    }
    // Called only after successful extraction without omitted surfaces.
    for (int i = 0; i < brush->numSurfaces; ++i)
        if (qr_world_shader(brush->firstSurface[i].shader)->numDeforms) return 0;
    return 1;
}

// Check both local and rounded world positions. Translation alone can
// collapse a very small triangle when stored in single precision.
static int qr_brush_triangles(const QRWorld *out, unsigned first) {
    for (unsigned i = first; i < out->triangles; ++i) {
        const QRWorldVertex *v = out->vertices + i * 3;
        double a[3], b[3], area2 = 0;
        for (int j = 0; j < 3; ++j) {
            for (int k = 0; k < 3; ++k)
                if (fabsf(v[k].xyz[j]) > 131072) return 0;
            a[j] = (double)v[1].xyz[j] - v[0].xyz[j];
            b[j] = (double)v[2].xyz[j] - v[0].xyz[j];
        }
        for (int j = 0; j < 3; ++j) {
            int k = (j + 1) % 3, l = (j + 2) % 3;
            double cross = a[k] * b[l] - a[l] * b[k];
            area2 += cross * cross;
        }
        if (area2 <= 1e-12) return 0;
    }
    return first < out->triangles;
}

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

// Only full-size rotating weapons with the same traced surfaces qualify. Track
// geometric correspondence, never a game entity, a handle or a score.
// Tokens are local to adjacent main views. No pointers leave this owner.
typedef struct {
    int model, skin, shader, variant;
    float origin[3];
    unsigned key, range;
    uint32_t surface_mask;
} QRPickup;
typedef struct {
    unsigned epoch, serial, snapshot, count;
    int time;
    QRPickup entries[255];
} QRPickupView;
static QRPickupView qr_prior_pickups, qr_current_pickups;
static unsigned qr_pickup_key = 255;

static int qr_pickup_pose(const refEntity_t *e, int time) {
    if (time < 0 || e->renderfx != RF_MINLIGHT || !e->nonNormalizedAxes ||
        e->frame || e->oldframe || e->backlerp != 0.0f) return 0;
    // The pinned weapon pickup rotates once per 2048 ms around its up
    // axis. Do not assign weapon history to a held weapon or a respawn.
    double yaw = (time & 2047) * (6.283185307179586 / 2048.0);
    double x = cos(yaw) * 1.5, y = sin(yaw) * 1.5;
    const double axes[3][3] = {{x,y,0}, {-y,x,0}, {0,0,1.5}};
    for (int i = 0; i < 3; ++i) {
        if (!qr_world_finite(e->origin[i]) || fabsf(e->origin[i]) > 131072) return 0;
        for (int j = 0; j < 3; ++j)
            if (!qr_world_finite(e->axis[i][j]) || fabs(e->axis[i][j] - axes[i][j]) > 0.001) return 0;
    }
    return 1;
}

static int qr_near_pickup(const QRPickup *a, const QRPickup *b) {
    if (a->model != b->model || a->skin != b->skin || a->shader != b->shader ||
        a->variant != b->variant) return 0;
    double d = 0;
    for (int j = 0; j < 3; ++j) {
        double delta = (double)a->origin[j] - b->origin[j];
        d += delta * delta;
    }
    return d <= 144.0;
}

static void qr_match_pickups(const trRefdef_t *view) {
    QRPickupView *cur = &qr_current_pickups, *old = &qr_prior_pickups;
    cur->epoch = qr_frame.generation;
    cur->time = view->time;
    cur->serial = view->qr_serial;
    cur->snapshot = view->qr_snapshot;
    int adjacent = cur->epoch == old->epoch && cur->serial == old->serial + 1 &&
        old->time >= 0 && cur->time > old->time && cur->time - old->time <= 100 &&
        cur->snapshot >= old->snapshot && cur->snapshot - old->snapshot <= 1;
    unsigned links[255] = {0}, from[255] = {0}, uses[255] = {0};
    if (adjacent) {
        for (unsigned i = 0; i < cur->count; ++i) {
            for (unsigned j = 0; j < old->count; ++j) {
                if (!qr_near_pickup(&cur->entries[i], &old->entries[j])) continue;
                from[i] = j;
                ++links[i];
                ++uses[j];
            }
        }
    }
    for (unsigned i = 0; i < cur->count; ++i) {
        QRPickup *item = &cur->entries[i];
        // Require one-to-one pairing even when the draw order changes.
        // Check the mask after counting aliases. An omitted blended layer
        // cannot disambiguate two nearby copies of the same pickup.
        if (links[i] == 1 && uses[from[i]] == 1 &&
            item->surface_mask == old->entries[from[i]].surface_mask) {
            item->key = old->entries[from[i]].key;
        } else {
            if (qr_pickup_key == 0x7fffffffu) {
                qr_clear_ranges();
                old->count = 0;
                return;
            }
            item->key = ++qr_pickup_key;
        }
        qr_ranges.ranges[item->range][0] = item->key;
    }
    *old = *cur;
}

static int qr_collect_actors(QRWorld *out, const trRefdef_t *view) {
    QRWorldLookup lookup = {0};
    qr_current_pickups.count = 0;
    int overflow = 0;
    if (view->num_entities < 0 || view->num_entities > MAX_REFENTITIES ||
        (view->num_entities && !view->entities)) return 0;
    // Count aliases before filtering. Even a skipped weapon submission
    // makes the correspondence with a snapshot mover ambiguous.
    unsigned submitted[256] = {0};
    if (qr_continuous && tr.world && view->qr_serial && view->qr_snapshot) {
        for (int i = 0; i < view->num_entities; ++i) {
            const model_t *model = qr_submitted_model(&view->entities[i].e);
            if (!model || model->type != MOD_BRUSH) continue;
            int index = qr_inline_index(model->bmodel);
            if (index > 0 && index < 256) ++submitted[index];
        }
    }
    for (int i = 0; i < view->num_entities; ++i) {
        const refEntity_t *entity = &view->entities[i].e;
        const model_t *model = qr_submitted_model(entity);
        if (!model || (entity->renderfx & (RF_FIRST_PERSON | RF_DEPTHHACK))) {
            ++qr_frame.skipped;
            continue;
        }
        lookup.actor_flags = entity->renderfx & RF_THIRD_PERSON ? QR_ACTOR_INDIRECT : 0u;
        if (model->type == MOD_MESH) {
            // Solid brush movers suppress legacy stencil shadows too, but
            // must still block light when a door closes.
            if (entity->renderfx & RF_NOSHADOW) lookup.actor_flags |= QR_ACTOR_NO_SHADOW;
            if (qr_collapsed_mesh(entity)) {
                ++qr_frame.skipped;
                continue;
            }
            unsigned first = out->triangles;
            uint32_t surface_mask;
            if (!qr_world_md3(out, &lookup, model, entity, ids, &surface_mask)) return 0;
            if (qr_continuous && view->qr_serial && view->qr_snapshot &&
                first < out->triangles &&
                qr_pickup_pose(entity, view->time)) {
                if (qr_ranges.count == 255) { overflow = 1; continue; }
                unsigned index = qr_current_pickups.count++;
                QRPickup *item = &qr_current_pickups.entries[index];
                item->range = qr_ranges.count++;
                item->model = entity->hModel;
                item->skin = entity->customSkin;
                item->shader = entity->customShader;
                item->variant = entity->skinNum;
                item->surface_mask = surface_mask;
                memcpy(item->origin, entity->origin, sizeof(item->origin));
                qr_ranges.ranges[item->range][1] = first;
                qr_ranges.ranges[item->range][2] = out->triangles - first;
            }
        } else if (model->type == MOD_BRUSH && tr.world && model->bmodel != tr.world->bmodels) {
            qr_scene_issue = QR_SCENE_BRUSH;
            const bmodel_t *brush = model->bmodel;
            int index = qr_inline_index(brush);
            if (index <= 0 || !tr.world->surfaces || brush->numSurfaces < 0 ||
                brush->numSurfaces > tr.world->numsurfaces) return 0;
            uintptr_t delta = (uintptr_t)brush->firstSurface - (uintptr_t)tr.world->surfaces;
            size_t stride = sizeof(msurface_t);
            unsigned first = out->triangles, omitted = out->omitted;
            if (delta % stride || delta / stride > (unsigned)(tr.world->numsurfaces - brush->numSurfaces))
                return 0;
            // Collision-only movers have a valid empty range, sometimes
            // starting one past the last surface. There is nothing to trace.
            if (!brush->numSurfaces) {
                ++qr_frame.skipped;
                continue;
            }
            if (!qr_world_brush(out, &lookup, brush, ids)) return 0;
            int track = index < 256 && submitted[index] == 1 &&
                (view->qr_brush[index / 32] & (1u << (index % 32))) &&
                omitted == out->omitted && qr_rigid_brush(entity, brush) && qr_brush_triangles(out, first);
            for (unsigned j = first * 3; j < out->triangles * 3; ++j)
                if (!qr_actor_transform(&out->vertices[j], entity)) return 0;
            if (track && qr_brush_triangles(out, first)) {
                if (qr_ranges.count == 255) { overflow = 1; continue; }
                uint32_t *range = qr_ranges.ranges[qr_ranges.count++];
                range[0] = (unsigned)index;
                range[1] = first;
                range[2] = out->triangles - first;
            }
        } else {
            ++qr_frame.skipped;
        }
    }
    if (overflow) {
        qr_clear_ranges();
        qr_prior_pickups.count = 0;
    } else qr_match_pickups(view);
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

static QRWorld *qr_stream_world;
void QR_EndCapture(void) {
    qr_prior_pickups.count = qr_current_pickups.count = 0;
    qr_clear_ranges();
    if (qr_stream_world) UnmapViewOfFile(qr_stream_world);
    qr_stream_world = NULL;
    qr_lamp_epoch = 0;
    qr_lamp_count = 0;
    qr_has_spots = 0;
    qr_frame_lamps = 0;
    if (qr_actors) VirtualFree(qr_actors, 0, MEM_RELEASE);
    qr_actors = NULL;
    memset(&qr_frame, 0, sizeof(qr_frame));
}

static void qr_discard_frame(void) {
    if (!qr_continuous) QR_EndCapture();
    else {
        qr_clear_ranges();
        memset(&qr_frame, 0, sizeof(qr_frame));
    }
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
            qr_has_spots = 0;
            for (int i = 0; i < qr_lamp_count; ++i)
                if (qr_lamps[i].reserved) qr_has_spots = 1;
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
    if (!qr_collect_actors(qr_actors, &backEnd.refdef)) {
        qr_clear_ranges();
        return;
    }
    if (qr_ranges.count) {
        qr_ranges.magic = qr_current_pickups.count ? 0x51525002u : 0x51525001u;
        qr_ranges.serial = backEnd.refdef.qr_serial;
        qr_ranges.snapshot = backEnd.refdef.qr_snapshot;
    }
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
    qr_range_bytes = 0;
    if (!qr_frame.version || qr_frame.generation != (unsigned)shared->epoch ||
        available < sizeof(qr_frame)) return 0;
    unsigned size = sizeof(qr_frame) + (qr_frame.count + qr_frame_lamps) * sizeof(QRPoint) + qr_frame.bytes;
    if (qr_frame.failed || size > available) {
        if (!qr_frame.failed) qr_scene_issue = QR_SCENE_CAPACITY;
        qr_frame.failed = 1;
        qr_frame.count = qr_frame.bytes = qr_frame_lamps = 0;
        qr_clear_ranges();
        return sizeof(qr_frame);
    }
    if (qr_ranges.count) {
        unsigned tail = 16u + qr_ranges.count * 12u;
        if (tail <= available - size) qr_range_bytes = tail;
    }
    return size + qr_range_bytes;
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
            // In v4 and v6 the final static record is a typed directional sun.
            header.version = qr_lamps[qr_frame_lamps - 1].reserved == 1 ? 0x51524604u : 0x51524603u;
            header.count |= qr_frame_lamps << 16;
        }
        if (qr_range_bytes) header.version = header.version == 0x51524604u ? 0x51524606u : 0x51524605u;
        // Spot v1 changes the meaning of radius and the last word. An
        // earlier reader must decline this frame, never trace it as a sphere.
        if (qr_frame_lamps && qr_has_spots) header.version |= 0x10u;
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
        if (qr_range_bytes) memcpy(dst + qr_frame.bytes, &qr_ranges, qr_range_bytes);
    }
}
