// SPDX-License-Identifier: GPL-2.0-or-later
// Private to the GL1 renderer translation unit. See NOTICE.md and COPYING.
#pragma once
#include <math.h>
#include <stddef.h>

// Inspect the IEEE-754 representation even under fast-math optimization.
static int qr_world_finite(float value) {
    uint32_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return (bits & 0x7f800000u) != 0x7f800000u;
}

static const shader_t *qr_world_shader(const shader_t *shader) {
    return shader && shader->remappedShader ? shader->remappedShader : shader;
}

// Return 1 for a usable approximation, 0 to omit, -1 to reject the packet.
// The first pass controls coverage. The v1 cutoff cannot express inverse
// masks, portals or blended transmission. Only static geometry admits sky.
static int qr_world_material(const shader_t *shader, const unsigned *texture_ids,
                             QRWorldMaterial *material, int include_sky) {
    shader = qr_world_shader(shader);
    if (!shader) return -1;
    if (!qr_world_finite(shader->sort)) return -1;
    if (shader->isSky) {
        if (!include_sky) return 0;
        *material = (QRWorldMaterial){0, 3u, 0.0f, 1.0f};
        return 1;
    }
    if (shader->sort != SS_OPAQUE && shader->sort != SS_SEE_THROUGH) return 0;
    int passes = shader->numUnfoggedPasses;
    if (passes < 0 || passes > MAX_SHADER_STAGES) return -1;
    if (!passes) return 0;
    if (!shader->stages[0]) return -1;
    unsigned state = shader->stages[0]->stateBits;
    unsigned mask = state & GLS_ATEST_BITS;
    unsigned blend = state & (GLS_SRCBLEND_BITS | GLS_DSTBLEND_BITS);
    if (!mask && (blend || shader->sort == SS_SEE_THROUGH)) return 0;
    if (mask == GLS_ATEST_LT_80) return 0;
    if (mask && mask != GLS_ATEST_GE_80 && mask != GLS_ATEST_GT_0) return -1;
    material->cutoff = mask == GLS_ATEST_GE_80 ? 0.5f : mask ? 1.0f / 255.0f : 0.0f;
    material->roughness = 0.7f;
    material->texture = 0;
    material->flags = shader->defaultShader || shader->numDeforms || blend;

    // Prefer a base-UV image to a generated environment or detail layer.
    // An opacity mask must come from the coverage pass itself.
    int best = 0;
    unsigned layers[2] = {0};
    for (int i = 0; i < passes; ++i) {
        const shaderStage_t *stage = shader->stages[i];
        if (!stage) return -1;
        for (int j = 0; j < NUM_TEXTURE_BUNDLES; ++j) {
            const textureBundle_t *bundle = &stage->bundle[j];
            if (bundle->isLightmap) continue;
            if (bundle->isVideoMap) {
                material->flags = 1;
                continue;
            }
            if (!bundle->image[0]) continue;
            if (best || bundle->numTexMods || bundle->numImageAnimations ||
                bundle->tcGen != TCGEN_TEXTURE) material->flags = 1;
            if (mask && i) continue;
            unsigned texnum = bundle->image[0]->texnum;
            unsigned id = texnum && texnum < 65536u ? texture_ids[texnum] : 0;
            if (id >= QR_TEXTURES) return -1;
            if (!id) {
                material->flags = 1;
                continue;
            }
            // Track the actual first two images separately from the fallback.
            // Only the background can approximate modified UVs.
            // A generated color or alpha requires the original stage data.
            // Treating vertex alpha as texture alpha can hide the entire base.
            if (include_sky == 1 && !mask && i < 2 && j == 0 &&
                stage->rgbGen == CGEN_IDENTITY &&
                (stage->alphaGen == AGEN_IDENTITY || stage->alphaGen == AGEN_SKIP) &&
                bundle->tcGen == TCGEN_TEXTURE && !bundle->numImageAnimations &&
                (!i || !bundle->numTexMods) && !stage->bundle[1].image[0] &&
                !stage->bundle[1].isVideoMap) layers[i] = id;
            int rank = bundle->tcGen == TCGEN_TEXTURE ? 2 : 1;
            if (rank > best) {
                best = rank;
                material->texture = id;
            }
        }
    }
    if (!best) {
        if (mask) return -1;
        material->flags = 1; // Texture zero selects the neutral white atlas texel.
    }
    if (layers[0] && layers[1]) {
        unsigned coverage = GLS_ATEST_BITS | GLS_SRCBLEND_BITS | GLS_DSTBLEND_BITS;
        if ((shader->stages[1]->stateBits & coverage) ==
            (GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA))
            material->flags |= 1u | (layers[1] << 2);
    }
    if (shader->qr_surface_light) material->flags |= 1u | (shader->qr_surface_light << 16);
    return 1;
}

static int qr_world_source(const shader_t *shader, const unsigned *texture_ids,
                           QRWorldMaterial *material) {
    return qr_world_material(shader, texture_ids, material, 0);
}

// GL1 stores shader clocks in double precision. Check before narrowing even
// under fast-math, where a floating comparison alone can miss NaN.
static int qr_world_uv_value(double value) {
    uint64_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return (bits & 0x7ff0000000000000ull) != 0x7ff0000000000000ull && fabs(value) <= 4096.0;
}

// Only called for an accepted static layer pair. Capture complete ordered
// subsets of scroll -> turbulence -> scale. Anything else leaves the original
// static approximation intact, including a clamped shader clock.
static QRWorldUV qr_world_base_uv(const shader_t *source) {
    const shader_t *shader = qr_world_shader(source);
    const textureBundle_t *base = &shader->stages[0]->bundle[0];
    const QRWorldUV inactive = {0};
    if (!base->texMods || base->numTexMods < 1 || base->numTexMods > 3 ||
        !qr_world_uv_value(shader->clampTime) || shader->clampTime != 0 ||
        !qr_world_uv_value(shader->timeOffset)) return inactive;
    QRWorldUV uv = {.scale = {1, 1}, .offset = (float)shader->timeOffset};
    int order = 0;
    for (int i = 0; i < base->numTexMods; ++i) {
        const texModInfo_t *mod = &base->texMods[i];
        if (mod->type == TMOD_SCROLL && order < 1) {
            memcpy(uv.scroll, mod->scroll, sizeof(uv.scroll));
            order = 1;
        } else if (mod->type == TMOD_TURBULENT && order < 2) {
            // GL1 turbulence ignores the waveform's base term.
            uv.amplitude = mod->wave.amplitude;
            uv.phase = mod->wave.phase;
            uv.frequency = mod->wave.frequency;
            order = 2;
        } else if (mod->type == TMOD_SCALE && order < 3) {
            memcpy(uv.scale, mod->scale, sizeof(uv.scale));
            order = 3;
        } else return inactive;
    }
    if (!qr_world_uv_value(uv.scroll[0]) || !qr_world_uv_value(uv.scroll[1]) ||
        !qr_world_uv_value(uv.scale[0]) || !qr_world_uv_value(uv.scale[1]) ||
        !qr_world_uv_value(uv.amplitude) || !qr_world_uv_value(uv.phase) ||
        !qr_world_uv_value(uv.frequency)) return inactive;
    // A genuine zero scale samples a fixed corner. Distinguish it from
    // the inactive record using a phase with zero turbulence amplitude.
    if (uv.scale[0] == 0 && uv.scale[1] == 0 && uv.amplitude == 0 &&
        uv.phase == 0 && uv.frequency == 0 && uv.offset == 0 &&
        uv.scroll[0] == 0 && uv.scroll[1] == 0) uv.phase = 1.0f;
    return uv;
}

// One-based links distinguish cutoffs, overlays, UVs, approximations and emission levels.
typedef struct {
    uint16_t first[QR_TEXTURES];
    uint16_t next[QR_WORLD_MATERIALS];
    unsigned actor_flags; // Replaced per submitted entity. Zero for the static lookup.
} QRWorldLookup;

static int qr_world_intern_uv(QRWorld *out, QRWorldLookup *lookup, QRWorldMaterial material,
                              QRWorldUV uv) {
    uint16_t *head = &lookup->first[material.texture];
    for (unsigned link = *head; link; link = lookup->next[link - 1]) {
        const QRWorldMaterial *saved = &out->table[link - 1];
        if (saved->flags == material.flags && saved->cutoff == material.cutoff &&
            !memcmp(&out->uv[link - 1], &uv, sizeof(uv)))
            return (int)link - 1;
    }
    if (out->materials >= QR_WORLD_MATERIALS) return -1;
    unsigned index = out->materials++;
    out->table[index] = material;
    out->uv[index] = uv;
    lookup->next[index] = *head;
    *head = (uint16_t)(index + 1);
    return (int)index;
}

static int qr_world_intern(QRWorld *out, QRWorldLookup *lookup, QRWorldMaterial material) {
    // Apply visibility to the key after static cover selection. The caller
    // still has the original shader flags for approximation accounting.
    material.flags |= lookup->actor_flags;
    return qr_world_intern_uv(out, lookup, material, (QRWorldUV){0});
}

static int qr_world_vertex(QRWorldVertex *vertex, unsigned material, const float *xyz,
                           const float *uv, const float *normal) {
    for (int i = 0; i < 3; ++i)
        if (!qr_world_finite(xyz[i]) || !qr_world_finite(normal[i])) return 0;
    if (!qr_world_finite(uv[0]) || !qr_world_finite(uv[1])) return 0;
    memcpy(vertex->xyz, xyz, sizeof(vertex->xyz));
    memcpy(vertex->uv, uv, sizeof(vertex->uv));
    memcpy(vertex->normal, normal, sizeof(vertex->normal));
    vertex->material = material;
    vertex->tint = 0xffffffffu; // No original baked vertex lighting.
    return 1;
}

static int qr_world_indexed(QRWorld *out, const surfaceType_t *data, unsigned material) {
    const srfSurfaceFace_t *face = NULL;
    const drawVert_t *verts = NULL;
    const int *indices;
    int points, count;
    if (*data == SF_FACE) {
        face = (const srfSurfaceFace_t *)data;
        points = face->numPoints;
        count = face->numIndices;
        if (points < 3 || points > MAX_FACE_POINTS) return 0;
        size_t offset = offsetof(srfSurfaceFace_t, points) + points * sizeof(face->points[0]);
        if ((size_t)face->ofsIndices != offset) return 0;
        indices = (const int *)((const unsigned char *)face + offset);
    } else {
        const srfTriangles_t *mesh = (const srfTriangles_t *)data;
        points = mesh->numVerts;
        count = mesh->numIndexes;
        indices = mesh->indexes;
        verts = mesh->verts;
        if (!indices || !verts || points < 3 || points > MAX_MAP_DRAW_VERTS) return 0;
    }
    if (count < 3 || count > MAX_MAP_DRAW_INDEXES || count % 3 ||
        (unsigned)count / 3 > QR_WORLD_TRIANGLES - out->triangles) return 0;
    QRWorldVertex *dst = out->vertices + 3 * out->triangles;
    const float sky_uv[2] = {0, 0};
    int sky = out->table[material].flags == 3u;
    for (int i = 0; i < count; ++i) {
        int index = indices[i];
        if (index < 0 || index >= points) return 0;
        if (face) {
            const float *point = face->points[index];
            if (!qr_world_vertex(dst + i, material, point, sky ? sky_uv : point + 3,
                                 face->plane.normal)) return 0;
        } else {
            const drawVert_t *v = &verts[index];
            if (!qr_world_vertex(dst + i, material, v->xyz, sky ? sky_uv : v->st, v->normal))
                return 0;
        }
    }
    out->triangles += (unsigned)count / 3;
    return 1;
}

// Use all stitched rows and columns. Preserve the GL1 diagonal and winding.
static int qr_world_grid(QRWorld *out, const srfGridMesh_t *grid, unsigned material) {
    int width = grid->width, height = grid->height;
    if (width < 2 || width > MAX_GRID_SIZE || height < 2 || height > MAX_GRID_SIZE)
        return 0;
    unsigned triangles = 2u * (width - 1) * (height - 1);
    if (triangles > QR_WORLD_TRIANGLES - out->triangles) return 0;
    QRWorldVertex *dst = out->vertices + 3 * out->triangles;
    const float sky_uv[2] = {0, 0};
    int sky = out->table[material].flags == 3u;
    const int offsets[] = {0, width, 1, 1, width, width + 1};
    for (int y = 0; y < height - 1; ++y) {
        for (int x = 0; x < width - 1; ++x) {
            for (int i = 0; i < 6; ++i) {
                const drawVert_t *v = &grid->verts[y * width + x + offsets[i]];
                if (!qr_world_vertex(dst++, material, v->xyz, sky ? sky_uv : v->st, v->normal))
                    return 0;
            }
        }
    }
    out->triangles += triangles;
    return 1;
}

static int qr_world_valid_model(const bmodel_t *model) {
    return model && model->firstSurface && model->numSurfaces > 0 &&
           model->numSurfaces <= MAX_MAP_DRAW_SURFS;
}

static int qr_world_geometry(surfaceType_t type) {
    return type == SF_FACE || type == SF_TRIANGLES || type == SF_GRID;
}

// Renderer thread, once per map. Borrow bmodel zero during capture. Only
// supported sky surfaces can supply a direction toward the sun in Quake axes.
// Zero both outputs on missing, invalid or conflicting directives.
static int qr_world_sun(const bmodel_t *model, float direction[3], float irradiance[3]) {
    if (!direction || !irradiance) return 0;
    memset(direction, 0, 3 * sizeof(float));
    memset(irradiance, 0, 3 * sizeof(float));
    if (!qr_world_valid_model(model)) return 0;
    float unit[3] = {0}, rgb[3] = {0};
    int found = 0;
    for (int i = 0; i < model->numSurfaces; ++i) {
        const msurface_t *surface = &model->firstSurface[i];
        if (!surface->data) return 0;
        if (!qr_world_geometry(*surface->data)) continue;
        const shader_t *shader = qr_world_shader(surface->shader);
        if (!shader || !qr_world_finite(shader->sort)) return 0;
        if (!shader->isSky) continue;
        if (shader->qr_sun_state < 0) return 0;
        const float *d = shader->qr_sun_direction, *light = shader->qr_sun_irradiance;
        float length2 = 0;
        for (int j = 0; j < 3; ++j) {
            if (!qr_world_finite(d[j]) || fabsf(d[j]) > 1.001f ||
                !qr_world_finite(light[j]) || light[j] < 0 || light[j] > 65504.0f * 255.0f)
                return 0;
            length2 += d[j] * d[j];
        }
        if (!(light[0] || light[1] || light[2])) continue;
        if (fabsf(length2 - 1.0f) > 0.001f) return 0;
        float length = sqrtf(length2);
        for (int j = 0; j < 3; ++j) {
            float value = d[j] / length;
            if (found && (fabsf(value - unit[j]) > 0.00001f || light[j] != rgb[j])) return 0;
            if (!found) {
                unit[j] = value;
                rgb[j] = light[j];
            }
        }
        found = 1;
    }
    // A fast-math float reciprocal can round the upper bound above 65504.
    for (int j = 0; j < 3; ++j) rgb[j] = fminf(rgb[j] / 255.0f, 65504.0f);
    if (!(rgb[0] || rgb[1] || rgb[2])) return 0;
    memcpy(direction, unit, sizeof(unit));
    memcpy(irradiance, rgb, sizeof(rgb));
    return 1;
}

// Append one contiguous brush model, including its nonvisible surfaces.
static int qr_world_append(QRWorld *out, QRWorldLookup *lookup, const bmodel_t *model,
                           const unsigned *texture_ids, int include_sky) {
    if (!qr_world_valid_model(model)) return 0;
    out->surfaces += (unsigned)model->numSurfaces;
    for (int i = 0; i < model->numSurfaces; ++i) {
        const msurface_t *surface = &model->firstSurface[i];
        const surfaceType_t *data = surface->data;
        if (!data) return 0;
        if (!qr_world_geometry(*data)) {
            ++out->omitted;
            continue;
        }
        QRWorldMaterial material;
        int result = qr_world_material(surface->shader, texture_ids, &material, include_sky);
        if (result < 0) return 0;
        if (!result) {
            ++out->omitted;
            continue;
        }
        int index = (material.flags & 0x7ffcu)
            ? qr_world_intern_uv(out, lookup, material, qr_world_base_uv(surface->shader))
            : qr_world_intern(out, lookup, material);
        if (index < 0) return 0;
        if (*data == SF_GRID) {
            if (!qr_world_grid(out, (const srfGridMesh_t *)data, (unsigned)index)) return 0;
        } else if (!qr_world_indexed(out, data, (unsigned)index)) {
            return 0;
        }
        if (material.flags & 1u) ++out->approximate;
    }
    return 1;
}

static int qr_world_brush(QRWorld *out, QRWorldLookup *lookup, const bmodel_t *model,
                          const unsigned *texture_ids) {
    return qr_world_append(out, lookup, model, texture_ids, 0);
}

// Renderer thread, once per generation after registration. Borrow the loaded
// bmodel zero and 65536-entry image map for this call only. The caller owns a
// fresh writing slot and publishes only on success (1). Discard all partial
// output on failure (0). No protocol state, generation or engine writes here.
static int qr_extract_world(QRWorld *out, const bmodel_t *model, const unsigned *texture_ids) {
    if (!out || !texture_ids || out->surfaces || out->omitted || out->approximate ||
        out->materials || out->triangles) return 0;
    QRWorldLookup lookup = {0};
    return qr_world_append(out, &lookup, model, texture_ids, 1) && out->triangles != 0;
}
